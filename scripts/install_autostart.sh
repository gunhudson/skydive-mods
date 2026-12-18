#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LABEL="local.skydive-voice-companion"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
MODE="${1:-}"

mkdir -p "$HOME/Library/LaunchAgents"

if [[ "$MODE" == "--headless" ]]; then
  ARGS_XML="    <string>$ROOT/scripts/start.sh</string>
    <string>--headless</string>"
else
  ARGS_XML="    <string>$ROOT/scripts/start.sh</string>"
fi

cat <<PLIST >"$PLIST"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
${ARGS_XML}
  </array>
  <key>WorkingDirectory</key>
  <string>${ROOT}</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${ROOT}/.autostart.log</string>
  <key>StandardErrorPath</key>
  <string>${ROOT}/.autostart.log</string>
</dict>
</plist>
PLIST

launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Installed login auto-start LaunchAgent: $PLIST"
echo "To remove later: ./scripts/uninstall_autostart.sh"
