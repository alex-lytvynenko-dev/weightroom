#!/bin/bash
# Sets up weightroom: a private Python environment, then WeightRoom.app on the Desktop (or the folder given as $1).
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
DEST="${1:-$HOME/Desktop}"
APP="$DEST/WeightRoom.app"

if [ ! -x "$DIR/.venv/bin/python" ]; then
  echo "Creating the Python environment (rumps for the menu bar, pywebview for the window)..."
  python3 -m venv "$DIR/.venv"
  "$DIR/.venv/bin/pip" install -q rumps pywebview
fi
PY="$DIR/.venv/bin/python"

rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$DIR/docs/images/WeightRoom.icns" "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>WeightRoom</string>
  <key>CFBundleIdentifier</key><string>local.weightroom</string>
  <key>CFBundleExecutable</key><string>weightroom</string>
  <key>CFBundleIconFile</key><string>WeightRoom</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PL
cat > "$APP/Contents/MacOS/weightroom" <<LAUNCH
#!/bin/bash
# Starts the WeightRoom menu bar app if needed, then opens its window.
export USER="\${USER:-\$(id -un)}"
export PATH="\$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:\$PATH"
URL="http://127.0.0.1:8765/"
if ! curl -sf -m 1 "\${URL}api/state" >/dev/null; then
  nohup "$PY" "$DIR/menubar.py" >> "\$HOME/Library/Logs/weightroom.log" 2>&1 &
  for _ in \$(seq 1 40); do curl -sf -m 1 "\${URL}api/state" >/dev/null && break; sleep 0.25; done
fi
pkill -f "$DIR/window.py" 2>/dev/null
nohup "$PY" "$DIR/window.py" "\$URL" >> "\$HOME/Library/Logs/weightroom.log" 2>&1 &
LAUNCH
chmod +x "$APP/Contents/MacOS/weightroom"
touch "$APP"  # makes Finder pick up a changed icon
echo "Created $APP"
