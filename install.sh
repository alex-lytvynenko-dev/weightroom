#!/bin/bash
# Builds weightroom and puts WeightRoom.app on the Desktop (or in the folder given as $1).
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
DEST="${1:-$HOME/Desktop}"
APP="$DEST/WeightRoom.app"

if ! xcrun --find swift >/dev/null 2>&1; then
  echo "weightroom is built with Apple's Swift compiler. Install it with: xcode-select --install" >&2
  exit 1
fi
echo "Building weightroom..."
swift build --package-path "$DIR" -c release --product weightroom
BIN="$(swift build --package-path "$DIR" -c release --show-bin-path)/weightroom"

rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/weightroom"
cp "$DIR/index.html" "$DIR/docs/images/WeightRoom.icns" "$APP/Contents/Resources/"
# NSAllowsArbitraryLoads: the dashboard, Ollama and LM Studio are plain http on 127.0.0.1, and
# WEIGHTROOM_API_URL may point at a local proxy.
cat > "$APP/Contents/Info.plist" <<'PL'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>WeightRoom</string>
  <key>CFBundleIdentifier</key><string>local.weightroom</string>
  <key>CFBundleExecutable</key><string>weightroom</string>
  <key>CFBundleIconFile</key><string>WeightRoom</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoads</key><true/></dict>
</dict></plist>
PL
plutil -insert WeightRoomSourceFolder -string "$DIR" "$APP/Contents/Info.plist"  # where to look for .env
codesign --force --sign - "$APP" 2>/dev/null
touch "$APP"  # makes Finder pick up a changed icon
"$APP/Contents/MacOS/weightroom" refresh-login-item  # start at login, if on, now uses this copy
echo "Created $APP"
echo "If WeightRoom is already running, quit it from the menu bar and open it again."
