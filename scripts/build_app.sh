#!/usr/bin/env bash
set -euo pipefail

if ! command -v swiftc >/dev/null 2>&1; then
  echo "swiftc not found. Install Xcode Command Line Tools first: xcode-select --install" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="$ROOT/build/SkydiveVoiceCompanion.app"
BIN_PATH="$APP_BUNDLE/Contents/MacOS/SkydiveVoiceCompanion"
PLAYER_BIN="$ROOT/build/skydive-stream-player"
TRACKER_BIN="$ROOT/build/blue_pointer_tracker"

mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources" "$ROOT/build"
cp "$ROOT/app/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

swiftc \
  -O \
  -framework AppKit \
  -framework Carbon \
  -framework AVFoundation \
  -framework CoreAudio \
  "$ROOT/app/SkydiveVoiceCompanion.swift" \
  -o "$BIN_PATH"

chmod +x "$BIN_PATH"
codesign --force --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true
echo "Built $APP_BUNDLE"

swiftc \
  -O \
  -framework AVFoundation \
  "$ROOT/player/StreamPlayer.swift" \
  -o "$PLAYER_BIN"

chmod +x "$PLAYER_BIN"
echo "Built $PLAYER_BIN"

swiftc \
  -O \
  -framework CoreGraphics \
  -framework Foundation \
  "$ROOT/player/BluePointerTracker.swift" \
  -o "$TRACKER_BIN"

chmod +x "$TRACKER_BIN"
echo "Built $TRACKER_BIN"
