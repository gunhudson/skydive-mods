#!/usr/bin/env bash
set -euo pipefail

LABEL="local.skydive-voice-companion"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"

launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
if [[ -f "$PLIST" ]]; then
  rm -f "$PLIST"
  echo "Removed LaunchAgent: $PLIST"
else
  echo "LaunchAgent not installed ($PLIST)"
fi
