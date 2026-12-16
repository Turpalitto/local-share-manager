#!/usr/bin/env bash
#
# Builds "Local Share Manager.app" from the Swift package.
#
# The repository used to depend on an external, undocumented bundling step:
# ARCHITECTURE.md said the helper had to be placed into Contents/Helpers "from
# outside". This script is that step, so a clean clone can produce the app.
#
# Usage:
#   scripts/build-app.sh              # debug build, ad-hoc signature
#   CONFIGURATION=release scripts/build-app.sh
#   CODESIGN_IDENTITY="Developer ID Application: ..." scripts/build-app.sh
#   scripts/build-app.sh --zip        # also produce build/LocalShareManager.zip

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIGURATION="${CONFIGURATION:-debug}"
APP_NAME="Local Share Manager"
BUNDLE_ID="com.localshare.manager"
VERSION="${VERSION:-1.2.0}"
BUILD_NUMBER="${BUILD_NUMBER:-$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)}"
IDENTITY="${CODESIGN_IDENTITY:--}"
# Extra SwiftPM flags, e.g. SWIFT_FLAGS=--disable-sandbox inside a sandboxed
# automation shell where nested sandbox-exec is not permitted.
SWIFT_FLAGS="${SWIFT_FLAGS:-}"
MAKE_ZIP=0
for arg in "$@"; do
  case "$arg" in
    --zip) MAKE_ZIP=1 ;;
    *) echo "unknown argument: $arg" >&2; exit 64 ;;
  esac
done

BUILD_DIR="$ROOT/build"
APP="$BUILD_DIR/$APP_NAME.app"

cd "$ROOT"
echo "==> Building ($CONFIGURATION)"
swift build -c "$CONFIGURATION" $SWIFT_FLAGS --product LocalShareManager
swift build -c "$CONFIGURATION" $SWIFT_FLAGS --product LocalShareAgent
BIN_DIR="$(swift build -c "$CONFIGURATION" $SWIFT_FLAGS --show-bin-path)"

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"
install -m 755 "$BIN_DIR/LocalShareManager" "$APP/Contents/MacOS/LocalShareManager"
install -m 755 "$BIN_DIR/LocalShareAgent" "$APP/Contents/Helpers/LocalShareAgent"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>ru</string>
    <key>CFBundleExecutable</key><string>LocalShareManager</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <!-- Local dev servers are plain HTTP on the LAN; ATS still applies to the
         public HTTPS tunnel, so only local networking is exempted. -->
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key><true/>
    </dict>
</dict>
</plist>
PLIST

echo "==> Signing (identity: $IDENTITY)"
codesign --force --deep --sign "$IDENTITY" "$APP"
codesign --verify --verbose "$APP"

if [ "$MAKE_ZIP" = "1" ]; then
  echo "==> Zipping"
  ditto -c -k --keepParent "$APP" "$BUILD_DIR/LocalShareManager.zip"
fi

echo "==> Done: $APP"
