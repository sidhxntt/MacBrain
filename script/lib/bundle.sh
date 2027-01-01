# Shared by build_and_run.sh, release.sh and gate.sh: how the package is built
# and what the app bundle contains. Source it after setting ROOT_DIR.

APP_NAME="MacBrain"
BUNDLE_ID="com.macbrain.app"
MIN_SYSTEM_VERSION="14.0"
CLANG_CACHE_DIR="/tmp/macbrain-clang-cache"
SWIFTPM_CACHE_DIR="/tmp/macbrain-swiftpm-cache"

app_version() {
  echo "${MACBRAIN_VERSION:-$(tr -d '[:space:]' <"$ROOT_DIR/VERSION")}"
}

# Grows with every commit, so a later build of the same version is newer.
app_build_number() {
  echo "${MACBRAIN_BUILD_NUMBER:-$(git -C "$ROOT_DIR" rev-list --count HEAD 2>/dev/null || echo 1)}"
}

app_revision() {
  git -C "$ROOT_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown
}

# Closes MacBrain and waits until it is gone.
close_app() {
  pkill -x "$APP_NAME" >/dev/null 2>&1 || true
  for _ in {1..50}; do
    pgrep -x "$APP_NAME" >/dev/null || return 0
    sleep 0.1
  done
}

swift_package() {
  mkdir -p "$CLANG_CACHE_DIR" "$SWIFTPM_CACHE_DIR"
  env CLANG_MODULE_CACHE_PATH="$CLANG_CACHE_DIR" SWIFTPM_CACHE_PATH="$SWIFTPM_CACHE_DIR" \
    swift "$@"
}

# install_resources <the bundle's Resources folder>
# The icon, the painted name and the fonts.
install_resources() {
  mkdir -p "$1/Fonts"
  install -m 644 "$ROOT_DIR/Resources/AppIcon.icns" "$ROOT_DIR/Resources/signature.svg" "$1/"
  install -m 644 "$ROOT_DIR"/Resources/Fonts/* "$1/Fonts/"
}

# write_info_plist <path>
write_info_plist() {
  cat >"$1" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>$APP_NAME</string>
  <key>ATSApplicationFontsPath</key><string>Fonts</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>MacBrain</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$(app_version)</string>
  <key>CFBundleVersion</key><string>$(app_build_number)</string>
  <key>MacBrainRevision</key><string>$(app_revision)</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>$MIN_SYSTEM_VERSION</string>
  <key>NSAppleEventsUsageDescription</key><string>MacBrain uses Automation to sync Apple Notes and Apple Mail locally on this Mac.</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>MacBrain reads your Calendar locally to recall work context.</string>
  <key>NSRemindersFullAccessUsageDescription</key><string>MacBrain reads your Reminders locally to recall work context.</string>
  <key>NSContactsUsageDescription</key><string>MacBrain reads Contacts locally to identify people in your work context.</string>
  <key>NSPhotoLibraryUsageDescription</key><string>MacBrain reads Photos metadata locally to recall work context; it does not import original media.</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST
}
