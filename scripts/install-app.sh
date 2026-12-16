#!/usr/bin/env bash
#
# Builds and installs the app into ~/Applications, then relaunches it if it was
# running. This is the "update the program" step:
#
#   scripts/install-app.sh                 # release build, install, relaunch
#   CONFIGURATION=debug scripts/install-app.sh
#   DEST_DIR=/Applications scripts/install-app.sh   # needs write access
#
# The previous bundle is kept as "Local Share Manager.app.backup-<timestamp>";
# the three newest backups are retained.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Local Share Manager"
DEST_DIR="${DEST_DIR:-$HOME/Applications}"
TARGET="$DEST_DIR/$APP_NAME.app"

CONFIGURATION="${CONFIGURATION:-release}" "$ROOT/scripts/build-app.sh" "$@"

mkdir -p "$DEST_DIR"

WAS_RUNNING=0
if pgrep -f "$TARGET/Contents/MacOS/LocalShareManager" >/dev/null 2>&1; then
  WAS_RUNNING=1
  echo "==> Stopping the running instance"
  pkill -f "$TARGET/Contents/MacOS/LocalShareManager" || true
  sleep 1
fi

if [ -d "$TARGET" ]; then
  BACKUP="$DEST_DIR/$APP_NAME.app.backup-$(date +%Y%m%d-%H%M%S)"
  cp -R "$TARGET" "$BACKUP"
  echo "==> Backup: $BACKUP"
fi

echo "==> Installing to $TARGET"
rm -rf "$TARGET"
cp -R "$ROOT/build/$APP_NAME.app" "$TARGET"
codesign --verify "$TARGET"

# Keep the three newest backups.
if [ -d "$DEST_DIR" ]; then
  ls -1dt "$DEST_DIR/$APP_NAME.app.backup-"* 2>/dev/null | tail -n +4 | while read -r old; do
    rm -rf "$old"
  done
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$TARGET/Contents/Info.plist" 2>/dev/null || echo '?')"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$TARGET/Contents/Info.plist" 2>/dev/null || echo '?')"

echo "==> Launching"
open "$TARGET"
echo "==> Updated: $TARGET  version $VERSION ($BUILD)"
