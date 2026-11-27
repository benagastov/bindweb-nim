#!/usr/bin/env bash
# Easy 1-command launcher for Nim BindWeb WASM IDE on Linux & macOS.
#
# Usage:
#   ./start.sh                       # Launch IDE locally (Option B enabled for current dir)
#   ./start.sh --dir ~/my-project    # Launch IDE with a specific project folder
#   ./start.sh --static              # Option A: browser-only static server (no disk access)
#   ./start.sh --token               # Require fs.token instead of loopback --local-open
#   ./start.sh --port 8471           # Custom port (default: 8471)
#   ./start.sh --no-open             # Do not auto-open browser
#   ./start.sh --build-server        # Build native Nim bin/ideserve before starting
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST="127.0.0.1"
PORT="8471"
STATIC_ONLY=0
USE_TOKEN=0
OPEN_BROWSER=1
BUILD_SERVER=0
DIRS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) HOST="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --dir|-d) DIRS+=("$2"); shift 2 ;;
    --static) STATIC_ONLY=1; shift ;;
    --token) USE_TOKEN=1; shift ;;
    --no-open) OPEN_BROWSER=0; shift ;;
    --build-server) BUILD_SERVER=1; shift ;;
    -h|--help)
      sed -n '2,12p' "$0" | sed 's/^# \?//'
      exit 0
      ;;
    *)
      if [[ -d "$1" ]]; then
        DIRS+=("$1"); shift
      else
        echo "Unknown option: $1" >&2; exit 2
      fi
      ;;
  esac
done

if [[ ! -f "$ROOT/dist/index.html" ]]; then
  echo "ERROR: $ROOT/dist/index.html not found." >&2
  echo "Make sure you downloaded/cloned the complete repository." >&2
  exit 1
fi

URL="http://${HOST}:${PORT}/"

open_url_bg() {
  [[ "$OPEN_BROWSER" -eq 1 ]] || return 0
  (
    sleep 1
    if command -v xdg-open >/dev/null 2>&1; then
      xdg-open "$URL" >/dev/null 2>&1 || true
    elif command -v open >/dev/null 2>&1; then
      open "$URL" >/dev/null 2>&1 || true
    fi
  ) &
}

if [[ "$BUILD_SERVER" -eq 1 ]]; then
  if ! command -v nim >/dev/null 2>&1; then
    echo "ERROR: --build-server requires Nim (https://nim-lang.org/install.html)" >&2
    exit 1
  fi
  mkdir -p "$ROOT/bin"
  echo "[ide] Compiling native Nim server -> bin/ideserve ..."
  nim c -d:release -o:"$ROOT/bin/ideserve" "$ROOT/server/ideserve.nim"
fi

if [[ "$STATIC_ONLY" -eq 1 ]]; then
  echo "[ide] Starting Option A (Browser-Only Static Mode) at $URL"
  open_url_bg
  if command -v python3 >/dev/null 2>&1; then
    exec python3 -m http.server "$PORT" --bind "$HOST" -d "$ROOT/dist"
  elif command -v npx >/dev/null 2>&1; then
    exec npx --yes serve -l "tcp://${HOST}:${PORT}" "$ROOT/dist"
  else
    echo "ERROR: Please install Python 3 (python3) or Node.js to start the local server." >&2
    exit 1
  fi
fi

# Option B: Local Folder Mode (supports File -> Open Server Folder...)
if [[ ${#DIRS[@]} -eq 0 && ! -f "$ROOT/workspaces.conf" ]]; then
  DIRS+=("$(pwd)")
fi

AUTH_FLAG="--local-open"
if [[ "$USE_TOKEN" -eq 1 || ("$HOST" != "127.0.0.1" && "$HOST" != "localhost" && "$HOST" != "::1") ]]; then
  AUTH_FLAG=""
fi

echo "========================================================="
echo "  Nim BindWeb WASM IDE (Option B: Local Folder Mode)"
echo "  URL: $URL"
echo "  Press Ctrl+C to stop."
echo "========================================================="
open_url_bg

# Prefer native compiled ideserve if present; else zero-dependency Python 3 server
if [[ -x "$ROOT/bin/ideserve" ]]; then
  ARGS=(--host "$HOST" --port "$PORT" --web "$ROOT/dist")
  [[ -n "$AUTH_FLAG" ]] && ARGS+=("$AUTH_FLAG")
  for d in "${DIRS[@]}"; do ARGS+=(--dir "$d"); done
  exec "$ROOT/bin/ideserve" "${ARGS[@]}"
elif command -v python3 >/dev/null 2>&1; then
  ARGS=(--host "$HOST" --port "$PORT" --web "$ROOT/dist")
  [[ -n "$AUTH_FLAG" ]] && ARGS+=("$AUTH_FLAG")
  for d in "${DIRS[@]}"; do ARGS+=(--dir "$d"); done
  exec python3 "$ROOT/server/ide_local_server.py" "${ARGS[@]}"
elif command -v nim >/dev/null 2>&1; then
  mkdir -p "$ROOT/bin"
  echo "[ide] Building native Nim server (first run only)..."
  nim c -d:release -o:"$ROOT/bin/ideserve" "$ROOT/server/ideserve.nim"
  ARGS=(--host "$HOST" --port "$PORT" --web "$ROOT/dist")
  [[ -n "$AUTH_FLAG" ]] && ARGS+=("$AUTH_FLAG")
  for d in "${DIRS[@]}"; do ARGS+=(--dir "$d"); done
  exec "$ROOT/bin/ideserve" "${ARGS[@]}"
else
  echo "ERROR: Neither Python 3 nor Nim was found." >&2
  echo "Run ./install.sh or install Python 3 (e.g. sudo apt install python3) and try again." >&2
  exit 1
fi
