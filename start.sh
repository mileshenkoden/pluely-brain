#!/bin/zsh
# Start local STT (whisper.cpp) on :8786 and Claude brain proxy on :8787
set -euo pipefail

cd "${0:A:h}"

BRAIN_PORT="${BRAIN_PORT:-8787}"
WHISPER_BIN="${WHISPER_BIN:-$(command -v whisper-server 2>/dev/null || echo /opt/homebrew/bin/whisper-server)}"
WHISPER_LANG="${WHISPER_LANG:-auto}"
MODEL_PATH="models/ggml-large-v3-turbo-q5_0.bin"
APP="$HOME/Applications/Claude Helper.app"

if [[ ! -x "$WHISPER_BIN" ]]; then
  echo "error: whisper-server not found at $WHISPER_BIN" >&2
  exit 1
fi
if [[ ! -f "$MODEL_PATH" ]]; then
  echo "error: whisper model not found at $MODEL_PATH" >&2
  exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "error: python3 not found in PATH" >&2
  exit 1
fi

pkill -f "whisper-server.*--port 8786([[:space:]]|$)" 2>/dev/null || true
pkill -f '(^|/)[Pp]ython[0-9.]*([[:space:]]+-[A-Za-z]+)*[[:space:]]+(.*/)?brain\.py([[:space:]]|$)' 2>/dev/null || true

free_port() {
  local port="$1"
  local pids
  pids=$(lsof -tiTCP:"$port" -sTCP:LISTEN 2>/dev/null || true)
  if [[ -n "$pids" ]]; then
    echo "$pids" | xargs kill 2>/dev/null || true
  fi
  for _ in {1..25}; do
    if ! lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.2
  done
  echo "warning: port $port is still in use" >&2
}

free_port 8786
free_port "$BRAIN_PORT"

# No --convert: Capture already sends 16 kHz mono 16-bit PCM WAV, and --convert would
# spawn ffmpeg for every audio chunk. WHISPER_LANG: auto (default) | uk | en
nohup "$WHISPER_BIN" -m "$MODEL_PATH" \
  --host 127.0.0.1 --port 8786 -l "$WHISPER_LANG" </dev/null > whisper.log 2>&1 &
STT_PID=$!

nohup python3 -u "$PWD/brain.py" </dev/null > brain.log 2>&1 &
BRAIN_PID=$!

stt_ready=0
for _ in {1..30}; do
  if ! kill -0 "$STT_PID" 2>/dev/null; then
    echo "error: whisper-server exited early (see whisper.log)" >&2
    break
  fi
  if curl -sf --max-time 2 -o /dev/null http://127.0.0.1:8786/; then
    stt_ready=1
    break
  fi
  sleep 1
done

brain_ready=0
for _ in {1..10}; do
  if ! kill -0 "$BRAIN_PID" 2>/dev/null; then
    echo "error: brain.py exited early (see brain.log)" >&2
    break
  fi
  if curl -sf --max-time 2 "http://127.0.0.1:${BRAIN_PORT}/" | grep -q '"mode"'; then
    brain_ready=1
    break
  fi
  sleep 0.5
done

if [[ $stt_ready -ne 1 || $brain_ready -ne 1 ]]; then
  [[ $stt_ready -ne 1 ]] && echo "error: STT did not become ready on :8786 (check whisper.log)" >&2
  [[ $brain_ready -ne 1 ]] && echo "error: brain did not become ready on :${BRAIN_PORT} (check brain.log)" >&2
  exit 1
fi

echo "started: STT http://127.0.0.1:8786/inference  brain http://127.0.0.1:${BRAIN_PORT}/v1/chat/completions"

if [[ -d "$APP" ]]; then
  if ! codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then
    echo "error: $APP has a broken/unsigned signature (breaks macOS Screen Recording TCC). Re-run ./helper/build.sh first." >&2
    exit 1
  fi
  open "$APP"
else
  echo "note: $APP not found; build it with ./helper/build.sh"
fi
