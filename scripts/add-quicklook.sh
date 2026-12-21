#!/usr/bin/env bash
# Puts the Quick Look extension (Space in Finder shows a .todo file as its checklist) into an app
# bundle and signs it. Run before signing the app itself.
#   scripts/add-quicklook.sh <BraceBox.app> <swift build bin dir> [signing identity] [--timestamp…]
set -euo pipefail
cd "$(dirname "$0")/.."
APP="$1"; BIN_DIR="$2"; IDENTITY="${3:-}"; TIMESTAMP="${4:---timestamp=none}"
EXT="$APP/Contents/PlugIns/BraceBoxQuickLook.appex"
rm -rf "$EXT"
mkdir -p "$EXT/Contents/MacOS"
cp "$BIN_DIR/BraceBoxQuickLook" "$EXT/Contents/MacOS/BraceBoxQuickLook"
cp Support/QuickLook-Info.plist "$EXT/Contents/Info.plist"
# Same version as the app, and an identifier under the app's (so a renamed copy keeps them paired).
for key in CFBundleShortVersionString CFBundleVersion; do
  /usr/libexec/PlistBuddy -c "Set $key $(/usr/libexec/PlistBuddy -c "Print $key" "$APP/Contents/Info.plist")" "$EXT/Contents/Info.plist"
done
/usr/libexec/PlistBuddy -c "Set CFBundleIdentifier $(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Contents/Info.plist").quicklook" "$EXT/Contents/Info.plist"
codesign --force --options runtime "$TIMESTAMP" --entitlements Support/QuickLook.entitlements --sign "${IDENTITY:--}" "$EXT" >/dev/null
