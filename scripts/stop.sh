#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

stop_pid_file() {
  local label="$1"
  local file="$2"
  local expected_script="$3"
  if [[ -f "$file" ]]; then
    local pid
    pid="$(tr -d '[:space:]' <"$file" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null; then
      local cmd
      cmd="$(ps -p "$pid" -o command= 2>/dev/null || true)"
      if [[ "$cmd" == *"$expected_script"* ]]; then
        kill "$pid" 2>/dev/null || true
        echo "Stopped ${label} (PID ${pid})"
      else
        echo "Skipped stale PID ${pid} for ${label} (command mismatch)"
      fi
    fi
    rm -f "$file"
  fi
}

stop_pid_file "local API" "$ROOT/.api.pid" "$ROOT/api/server.py"
stop_pid_file "Kokoro server" "$ROOT/.kokoro.pid" "$ROOT/kokoro/kokoro_server.py"

APP_BIN="$ROOT/build/SkydiveVoiceCompanion.app/Contents/MacOS/SkydiveVoiceCompanion"
if pkill -f "$APP_BIN" 2>/dev/null; then
  echo "Stopped SkydiveVoiceCompanion.app"
fi
