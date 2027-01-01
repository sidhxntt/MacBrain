#!/usr/bin/env bash
# Builds the version of MacBrain that is given to people: optimised, versioned,
# signed with the hardened runtime, notarised and stapled.
#
#   script/release.sh --dry-run   build and sign ad hoc; no Apple account needed,
#                                 nothing leaves this Mac
#   script/release.sh             the real thing
#
#   MACBRAIN_RELEASE_IDENTITY   "Developer ID Application: … (TEAMID)", in the keychain
#   MACBRAIN_NOTARY_PROFILE     a profile saved with `xcrun notarytool store-credentials`
#   MACBRAIN_VERSION            default: the VERSION file
#   MACBRAIN_BUILD_NUMBER       default: the number of commits
#
# Every run writes a new folder under dist/release and deletes nothing. It
# never starts or quits MacBrain and never touches dist/MacBrain.app, the bundle
# `make start` runs.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/bundle.sh
source "$ROOT_DIR/script/lib/bundle.sh"

DRY_RUN=0
case "${1:-}" in
  --dry-run) DRY_RUN=1 ;;
  "") ;;
  *) echo "usage: $0 [--dry-run]" >&2; exit 2 ;;
esac

fail() { echo "release: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

VERSION="$(app_version)"
BUILD_NUMBER="$(app_build_number)"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "the version must be three numbers such as 1.2.3, not \"$VERSION\""
[[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]] || fail "the build number must be a whole number, not \"$BUILD_NUMBER\""

IDENTITY="${MACBRAIN_RELEASE_IDENTITY:-}"
NOTARY_PROFILE="${MACBRAIN_NOTARY_PROFILE:-}"
if [[ $DRY_RUN = 0 ]]; then
  # Checked before the build, so a missing setting costs seconds, not minutes.
  [[ -n "$IDENTITY" ]] || fail "set MACBRAIN_RELEASE_IDENTITY to a \"Developer ID Application\" identity, or use --dry-run (make release DRY_RUN=1)"
  [[ "$IDENTITY" == "Developer ID Application:"* ]] || fail "MACBRAIN_RELEASE_IDENTITY must be a \"Developer ID Application\" identity; other Macs refuse any other kind"
  /usr/bin/security find-identity -v -p codesigning | /usr/bin/grep -Fq "\"$IDENTITY\"" || fail "the keychain has no valid identity of that name"
  [[ -n "$NOTARY_PROFILE" ]] || fail "set MACBRAIN_NOTARY_PROFILE to a notarytool keychain profile, or use --dry-run (make release DRY_RUN=1)"
  [[ -z "$(git -C "$ROOT_DIR" status --porcelain)" ]] || fail "commit your changes first: a release must be reproducible from its commit"
fi

NAME="$APP_NAME-$VERSION-$BUILD_NUMBER"
[[ $DRY_RUN = 1 ]] && NAME="$NAME-dry-run"
OUTPUT_DIR="$ROOT_DIR/dist/release/$NAME-$(date +%Y%m%d-%H%M%S)"
APP_BUNDLE="$OUTPUT_DIR/$APP_NAME.app"
ARCHIVE="$OUTPUT_DIR/$NAME.zip"

step "Building $APP_NAME $VERSION ($BUILD_NUMBER) from $(app_revision)"
cd "$ROOT_DIR"
swift_package build --disable-sandbox -c release --product "$APP_NAME"
BINARY="$(swift_package build --disable-sandbox -c release --show-bin-path)/$APP_NAME"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
install -m 755 "$BINARY" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
install -m 644 "$ROOT_DIR/top.svg" "$ROOT_DIR/center.svg" "$APP_BUNDLE/Contents/Resources/"
write_info_plist "$APP_BUNDLE/Contents/Info.plist"
/usr/bin/plutil -lint -s "$APP_BUNDLE/Contents/Info.plist"

step "Signing with the hardened runtime"
SIGN=(/usr/bin/codesign --force --options runtime --identifier "$BUNDLE_ID"
  --entitlements "$ROOT_DIR/script/MacBrain.entitlements")
if [[ $DRY_RUN = 1 ]]; then
  "${SIGN[@]}" --timestamp=none --sign - "$APP_BUNDLE"
else
  "${SIGN[@]}" --timestamp --sign "$IDENTITY" "$APP_BUNDLE"
fi
/usr/bin/codesign --verify --strict --verbose=2 "$APP_BUNDLE"
# Captured first: `grep -q` in a pipe ends codesign early, which pipefail
# reports as a failure.
SIGNATURE="$(/usr/bin/codesign --display --verbose=2 "$APP_BUNDLE" 2>&1)"
ENTITLEMENTS="$(/usr/bin/codesign --display --entitlements - --xml "$APP_BUNDLE" 2>/dev/null)"
grep -q 'flags=[^ ]*runtime' <<<"$SIGNATURE" || fail "the signature does not have the hardened runtime"
grep -q 'com.apple.security.automation.apple-events' <<<"$ENTITLEMENTS" || fail "the signature is missing the entitlements"

if [[ $DRY_RUN = 1 ]]; then
  step "Skipped in a dry run"
  echo "    signing with a Developer ID and a secure timestamp"
  echo "    xcrun notarytool submit … --keychain-profile <profile> --wait"
  echo "    xcrun stapler staple $APP_NAME.app"
  echo "    spctl --assess --type execute $APP_NAME.app"
else
  step "Notarising (uploads the app, none of your data, to Apple)"
  UPLOAD="$OUTPUT_DIR/notarisation-upload.zip"
  RESULT="$OUTPUT_DIR/notarisation.json"
  /usr/bin/ditto -c -k --keepParent "$APP_BUNDLE" "$UPLOAD"
  # notarytool can exit 0 for a rejected upload, so the status decides.
  /usr/bin/xcrun notarytool submit "$UPLOAD" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json >"$RESULT" || true
  STATUS="$(/usr/bin/plutil -extract status raw -o - "$RESULT" 2>/dev/null || echo unknown)"
  [[ "$STATUS" = Accepted ]] || fail "Apple answered \"$STATUS\". The reason: xcrun notarytool log <the id in $RESULT> --keychain-profile <profile>"
  /usr/bin/xcrun stapler staple "$APP_BUNDLE"
  /usr/sbin/spctl --assess --type execute --verbose "$APP_BUNDLE"
fi
# After stapling, so the ticket is inside and the app opens on an offline Mac.
/usr/bin/ditto -c -k --keepParent "$APP_BUNDLE" "$ARCHIVE"
(cd "$OUTPUT_DIR" && /usr/bin/shasum -a 256 "$NAME.zip" >"$NAME.zip.sha256")

step "Done"
echo "    $ARCHIVE"
echo "    sha256 $(cut -d' ' -f1 "$ARCHIVE.sha256")"
if [[ $DRY_RUN = 1 ]]; then
  echo "    A dry-run build only checks this script. Other Macs refuse to open it."
else
  echo "    Next: docs/release-checklist.md"
fi
