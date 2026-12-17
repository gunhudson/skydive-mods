#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

MODEL_URL="https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/kokoro-v1.0.onnx"
MODEL_SHA256="7d5df8ecf7d4b1878015a32686053fd0eebe2bc377234608764cc0ef3636a6c5"
VOICES_URL="https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/voices-v1.0.bin"
VOICES_SHA256="bca610b8308e8d99f32e6fe4197e7ec01679264efed0cac9140fe9c29f1fbf7d"

find_python() {
  local cand
  for cand in "${PYTHON_BIN:-}" python3.12 python3.13 python3.11 python3.10 python3; do
    [[ -z "$cand" ]] && continue
    local bin
    bin="$(command -v "$cand" 2>/dev/null || true)"
    if [[ -n "$bin" ]] && "$bin" -c 'import sys; raise SystemExit(0 if (3, 10) <= sys.version_info[:2] <= (3, 13) else 1)' 2>/dev/null; then
      echo "$bin"
      return 0
    fi
  done
  return 1
}

download_verified() {
  local url="$1"
  local dest="$2"
  local expected_sha="$3"
  if [[ -f "$dest" ]]; then
    local existing_sha
    existing_sha="$(shasum -a 256 "$dest" | awk '{print $1}')"
    if [[ "$existing_sha" == "$expected_sha" ]]; then
      echo "Verified existing $(basename "$dest")"
      return 0
    fi
    echo "Existing $(basename "$dest") checksum mismatch; re-downloading..." >&2
    rm -f "$dest"
  fi
  local tmp="${dest}.part.$$"
  trap 'rm -f "$tmp"' RETURN
  curl -fL --progress-bar "$url" -o "$tmp"
  local actual_sha
  actual_sha="$(shasum -a 256 "$tmp" | awk '{print $1}')"
  if [[ "$actual_sha" != "$expected_sha" ]]; then
    echo "SHA-256 mismatch for $(basename "$dest"): expected $expected_sha, got $actual_sha" >&2
    rm -f "$tmp"
    exit 1
  fi
  mv "$tmp" "$dest"
  trap - RETURN
  echo "Verified $(basename "$dest")"
}

PYTHON_SELECTED="$(find_python || true)"
if [[ -z "$PYTHON_SELECTED" ]]; then
  echo "Python 3.10 to 3.13 is required for kokoro-onnx (macOS stock Python 3.9 is too old)." >&2
  echo "Install it via Homebrew: brew install python@3.12" >&2
  exit 1
fi

echo "1/3 Creating Python virtual environment at $ROOT/.venv using $PYTHON_SELECTED ..."
"$PYTHON_SELECTED" -m venv "$ROOT/.venv"
"$ROOT/.venv/bin/python" -m pip install --upgrade pip
"$ROOT/.venv/bin/python" -m pip install -r "$ROOT/kokoro/requirements.txt"

echo "2/3 Downloading and verifying Kokoro-82M v1.0 model files (~337 MB total)..."
mkdir -p "$ROOT/models"
download_verified "$MODEL_URL" "$ROOT/models/kokoro-v1.0.onnx" "$MODEL_SHA256"
download_verified "$VOICES_URL" "$ROOT/models/voices-v1.0.bin" "$VOICES_SHA256"

echo "3/3 Building native macOS Voice Companion and audio helpers..."
"$ROOT/scripts/build_app.sh"

echo ""
echo "Setup complete. Run: ./scripts/start.sh"
