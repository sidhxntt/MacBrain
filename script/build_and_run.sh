#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-run}"
# The executable's name before the product was renamed.
LEGACY_APP_NAME="NotchBrain"
# NOTCHBRAIN_SIGNING_IDENTITY is the variable's name from before the rename.
LOCAL_SIGNING_IDENTITY="${MACBRAIN_SIGNING_IDENTITY:-${NOTCHBRAIN_SIGNING_IDENTITY:-MacBrain Local Code Signing}}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/bundle.sh
source "$ROOT_DIR/script/lib/bundle.sh"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
APP_CONTENTS="$APP_BUNDLE/Contents"
APP_MACOS="$APP_CONTENTS/MacOS"
APP_RESOURCES="$APP_CONTENTS/Resources"
APP_BINARY="$APP_MACOS/$APP_NAME"
INFO_PLIST="$APP_CONTENTS/Info.plist"

pkill -x "$APP_NAME" >/dev/null 2>&1 || true
pkill -x "$LEGACY_APP_NAME" >/dev/null 2>&1 || true
rm -rf "$DIST_DIR/$LEGACY_APP_NAME.app"

cd "$ROOT_DIR"
mkdir -p "$CLANG_CACHE_DIR" "$SWIFTPM_CACHE_DIR"
env CLANG_MODULE_CACHE_PATH="$CLANG_CACHE_DIR" SWIFTPM_CACHE_PATH="$SWIFTPM_CACHE_DIR" swift build --disable-sandbox
BUILD_BINARY="$(env CLANG_MODULE_CACHE_PATH="$CLANG_CACHE_DIR" SWIFTPM_CACHE_PATH="$SWIFTPM_CACHE_DIR" swift build --disable-sandbox --show-bin-path)/$APP_NAME"

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_MACOS"
mkdir -p "$APP_RESOURCES"
cp "$BUILD_BINARY" "$APP_BINARY"
chmod +x "$APP_BINARY"
cp "$ROOT_DIR/top.svg" "$APP_RESOURCES/top.svg"
cp "$ROOT_DIR/center.svg" "$APP_RESOURCES/center.svg"

write_info_plist "$INFO_PLIST"

# Bind the executable and Info.plist into a single, stable app identity. Prefer
# a persistent local signing identity when present; retain ad-hoc signing as a
# fallback for contributors who have not created one yet.
if /usr/bin/security find-identity -v -p codesigning | /usr/bin/grep -Fq "\"$LOCAL_SIGNING_IDENTITY\""; then
  /usr/bin/codesign --force --deep --sign "$LOCAL_SIGNING_IDENTITY" --identifier "$BUNDLE_ID" "$APP_BUNDLE"
else
  /usr/bin/codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$APP_BUNDLE"
fi

open_app() {
  /usr/bin/open -n "$APP_BUNDLE"
}

case "$MODE" in
  --bundle|bundle)
    echo "Built $APP_BUNDLE"
    ;;
  run)
    open_app
    ;;
  --debug|debug)
    lldb -- "$APP_BINARY"
    ;;
  --logs|logs)
    open_app
    /usr/bin/log stream --info --style compact --predicate "process == \"$APP_NAME\""
    ;;
  --telemetry|telemetry)
    open_app
    /usr/bin/log stream --info --style compact --predicate "subsystem == \"$BUNDLE_ID\""
    ;;
  --verify|verify)
    open_app
    sleep 1
    pgrep -x "$APP_NAME" >/dev/null
    echo "$APP_NAME launched successfully"
    ;;
  *)
    echo "usage: $0 [run|--bundle|--debug|--logs|--telemetry|--verify]" >&2
    exit 2
    ;;
esac
