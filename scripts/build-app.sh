#!/usr/bin/env bash
# Builds build/BraceBox.app. Usage: scripts/build-app.sh [--install]
#   --install  copies the app to /Applications (or ~/Applications) and (re)launches it.
# Signing: ad-hoc unless you set $SIGN_IDENTITY to a certificate you own.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN="$(swift build -c release --show-bin-path)/BraceBox"

APP="build/BraceBox.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/BraceBox"
cp Support/Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# App icon (rendered once, reused until draw.swift changes).
ICNS="build/AppIcon.icns"
if [[ ! -f "$ICNS" || scripts/assets/draw.swift -nt "$ICNS" ]]; then
  TMP="build/iconwork"; rm -rf "$TMP"; mkdir -p "$TMP/AppIcon.iconset"
  swift scripts/assets/draw.swift icon "$TMP/icon.png"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$TMP/AppIcon.iconset" -o "$ICNS"
fi
cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"

IDENTITY="${SIGN_IDENTITY:-}"
scripts/add-quicklook.sh "$APP" "$(dirname "$BIN")" "$IDENTITY"
codesign --force --options runtime --sign "${IDENTITY:--}" "$APP" >/dev/null
if [[ -n "$IDENTITY" ]]; then echo "Built $APP (signed with \"$IDENTITY\")"; else echo "Built $APP (ad-hoc signed)"; fi

if [[ "${1:-}" == "--install" ]]; then
  DEST_DIR="/Applications"; [[ -w "$DEST_DIR" ]] || { DEST_DIR="$HOME/Applications"; mkdir -p "$DEST_DIR"; }
  # Quit politely so unsaved documents get their Save prompt; never kill a running copy.
  if pgrep -x BraceBox >/dev/null; then
    osascript -e 'with timeout of 5 seconds' -e 'tell application "BraceBox" to quit' -e 'end timeout' >/dev/null 2>&1 || true
    for _ in $(seq 1 40); do pgrep -x BraceBox >/dev/null || break; sleep 0.25; done
    if pgrep -x BraceBox >/dev/null; then
      echo "BraceBox is still running (probably asking about unsaved changes). Quit it, then run this again." >&2
      exit 1
    fi
  fi
  rm -rf "$DEST_DIR/BraceBox.app"
  cp -R "$APP" "$DEST_DIR/"
  open "$DEST_DIR/BraceBox.app"
  echo "Installed to $DEST_DIR and launched. Open a file to get going."
fi
