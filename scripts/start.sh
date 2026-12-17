#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOST="${SKYDIVE_VOICE_HOST:-127.0.0.1}"
PORT="${SKYDIVE_VOICE_PORT:-8765}"
KOKORO_HOST="${KOKORO_HOST:-127.0.0.1}"
KOKORO_PORT="${KOKORO_PORT:-8880}"
KOKORO_URL="http://${KOKORO_HOST}:${KOKORO_PORT}"

KOKORO_PID_FILE="$ROOT/.kokoro.pid"
KOKORO_LOG_FILE="$ROOT/.kokoro.log"
API_PID_FILE="$ROOT/.api.pid"
API_LOG_FILE="$ROOT/.api.log"
APP_BUNDLE="$ROOT/build/SkydiveVoiceCompanion.app"

kokoro_healthy() {
  curl -fsS --max-time 1 "${KOKORO_URL}/health" >/dev/null 2>&1
}

api_healthy() {
  curl -fsS --max-time 1 "http://${HOST}:${PORT}/health" >/dev/null 2>&1
}

# 1. Start local Kokoro-82M server if installed and not already running
if [[ -x "$ROOT/.venv/bin/python" && -f "$ROOT/models/kokoro-v1.0.onnx" && -f "$ROOT/models/voices-v1.0.bin" ]]; then
  if ! kokoro_healthy; then
    nohup "$ROOT/.venv/bin/python" "$ROOT/kokoro/kokoro_server.py" \
      --host "$KOKORO_HOST" \
      --port "$KOKORO_PORT" \
      >"$KOKORO_LOG_FILE" 2>&1 &
    echo $! >"$KOKORO_PID_FILE"

    for _ in $(seq 1 80); do
      if kokoro_healthy; then
        break
      fi
      sleep 0.15
    done

    if ! kokoro_healthy; then
      echo "Failed to start local Kokoro server. Check $KOKORO_LOG_FILE" >&2
      exit 1
    fi
  fi
  echo "Kokoro server running at ${KOKORO_URL}"
else
  echo "Kokoro model/venv not found; starting companion API without local Kokoro server."
fi

# 2. Start local desktop TTS API
if [[ -n "${PYTHON_BIN:-}" ]]; then
  API_PYTHON="$PYTHON_BIN"
elif [[ -x "$ROOT/.venv/bin/python" ]]; then
  API_PYTHON="$ROOT/.venv/bin/python"
else
  API_PYTHON="$(command -v python3 || echo /usr/bin/python3)"
fi
if ! api_healthy; then
  KOKORO_BASE_URL="$KOKORO_URL" \
  nohup "$API_PYTHON" "$ROOT/api/server.py" \
    --host "$HOST" \
    --port "$PORT" \
    >"$API_LOG_FILE" 2>&1 &
  echo $! >"$API_PID_FILE"

  for _ in $(seq 1 25); do
    if api_healthy; then
      break
    fi
    sleep 0.1
  done

  if ! api_healthy; then
    echo "Failed to start local desktop API. Check $API_LOG_FILE" >&2
    exit 1
  fi
fi

echo "Local API running at http://${HOST}:${PORT}"

if [[ "${1:-}" == "--web" ]]; then
  open "http://${HOST}:${PORT}"
  exit 0
fi

if [[ "${1:-}" == "--headless" ]]; then
  exit 0
fi

if [[ ! -x "$APP_BUNDLE/Contents/MacOS/SkydiveVoiceCompanion" ]]; then
  "$ROOT/scripts/build_app.sh"
fi

open --env "SKYDIVE_VOICE_API_URL=http://${HOST}:${PORT}" "$APP_BUNDLE"
echo "Launched $APP_BUNDLE (press Control-Option-S anytime)"
