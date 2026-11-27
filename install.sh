#!/usr/bin/env bash
# Beginner-friendly installer for Nim BindWeb WASM IDE on Linux & macOS.
# Checks Python 3 / Nim, builds native bin/ideserve when Nim is available,
# creates workspaces.conf (if absent), and optionally links `bindweb-ide`.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "========================================================="
echo "  Nim BindWeb WASM IDE — Linux / macOS Setup"
echo "========================================================="
echo "Folder: $ROOT"
echo ""

HAS_PY=0
HAS_NIM=0
if command -v python3 >/dev/null 2>&1; then
  HAS_PY=1
  echo "[OK] Python 3 found: $(python3 --version)"
else
  echo "[!!] Python 3 not found."
fi

if command -v nim >/dev/null 2>&1; then
  HAS_NIM=1
  echo "[OK] Nim found: $(nim --version | head -n 1)"
else
  echo "[--] Nim not installed locally (optional: the IDE already compiles Nim -> WASM inside your browser!)."
fi

if [[ "$HAS_PY" -eq 0 && "$HAS_NIM" -eq 0 ]]; then
  echo ""
  echo "To launch the local server, install Python 3 first:"
  echo "  Ubuntu/Debian:  sudo apt update && sudo apt install -y python3"
  echo "  Fedora:         sudo dnf install -y python3"
  echo "  Arch:           sudo pacman -S python"
  echo "  macOS:          brew install python"
  exit 1
fi

if [[ "$HAS_NIM" -eq 1 ]]; then
  mkdir -p "$ROOT/bin"
  echo ""
  echo "[..] Compiling native Nim Option B server -> bin/ideserve ..."
  if nim c -d:release -o:"$ROOT/bin/ideserve" "$ROOT/server/ideserve.nim"; then
    echo "[OK] Built native server: $ROOT/bin/ideserve"
  else
    echo "[WARN] Native Nim build failed; start.sh will use zero-dependency Python 3 server instead."
  fi
fi

if [[ ! -f "$ROOT/workspaces.conf" ]]; then
  cp "$ROOT/deploy/workspaces.conf" "$ROOT/workspaces.conf"
  echo "[OK] Created $ROOT/workspaces.conf (edit it anytime to pin multiple project folders)"
fi

chmod +x "$ROOT/start.sh" "$ROOT/install.sh" "$ROOT/server/ide_local_server.py" 2>/dev/null || true

LOCAL_BIN="$HOME/.local/bin"
if [[ -d "$LOCAL_BIN" || -w "$HOME" ]]; then
  mkdir -p "$LOCAL_BIN"
  ln -sf "$ROOT/start.sh" "$LOCAL_BIN/bindweb-ide"
  echo "[OK] Linked command: $LOCAL_BIN/bindweb-ide"
fi

echo ""
echo "Setup complete! Start the IDE now:"
echo "  Option B (local folder):  ./start.sh --dir /path/to/your/project"
echo "  Option A (browser-only):  ./start.sh --static"
echo "  Full guide:               TUTORIAL.md"
