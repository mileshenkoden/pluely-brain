#!/bin/zsh
# Stop Claude Helper HUD, whisper-server (:8786) and brain.py (:8787) and confirm ports are free.
set -uo pipefail

cd "${0:A:h}"

BRAIN_PORT="${BRAIN_PORT:-8787}"

pkill -x ClaudeHelper 2>/dev/null || true
pkill -f "Claude Helper.app/Contents/MacOS" 2>/dev/null || true
pkill -f "whisper-server.*--port 8786([[:space:]]|$)" 2>/dev/null || true
pkill -f '(^|/)[Pp]ython[0-9.]*([[:space:]]+-[A-Za-z]+)*[[:space:]]+(.*/)?brain\.py([[:space:]]|$)' 2>/dev/null || true

port_pids() {
  lsof -tiTCP:"$1" -sTCP:LISTEN 2>/dev/null || true
}

free_port() {
  local port="$1" pids
  pids="$(port_pids "$port")"
  if [[ -n "$pids" ]]; then
    echo "$pids" | xargs kill 2>/dev/null || true
  fi
  for _ in {1..25}; do
    [[ -z "$(port_pids "$port")" ]] && return 0
    sleep 0.2
  done
  # Last resort after ~5 s of graceful wait
  pids="$(port_pids "$port")"
  [[ -n "$pids" ]] && echo "$pids" | xargs kill -9 2>/dev/null || true
  sleep 0.3
  [[ -z "$(port_pids "$port")" ]]
}

rc=0
for port in 8786 "$BRAIN_PORT"; do
  if free_port "$port"; then
    echo "port $port: free"
  else
    echo "error: port $port is still in use" >&2
    rc=1
  fi
done

if pgrep -x ClaudeHelper >/dev/null 2>&1; then
  echo "warning: ClaudeHelper is still running" >&2
  rc=1
else
  echo "ClaudeHelper: stopped"
fi

exit $rc
