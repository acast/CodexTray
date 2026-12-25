#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$ROOT_DIR/CodexTray.app"
APP_BIN="$APP_DIR/Contents/MacOS/CodexTray"
LAUNCH_PLIST="$HOME/Library/LaunchAgents/local.codex.tray.plist"
BUNDLE_ID="local.codex.tray"

mkdir -p "$APP_DIR/Contents/MacOS"

cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>CodexTray</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>CodexTray</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.2.0</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
EOF

cd "$ROOT_DIR"
swift build -c release

for target in "$APP_BIN" "$ROOT_DIR/dist/CodexTray.app/Contents/MacOS/CodexTray"; do
  [[ -d "${target:h}" ]] || continue
  pkill -f "^$target$" >/dev/null 2>&1 || true
  cp "$ROOT_DIR/.build/release/CodexTray" "$target.new"
  mv "$target.new" "$target"
done

if [[ -f "$LAUNCH_PLIST" ]]; then
  open "$APP_DIR"
fi
