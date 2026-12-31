#!/usr/bin/env bash
# Set up isolated competitor runtimes for the competitive benchmark harness.
#
#   benchmark/competitive/setup_competitors.sh [--python-only|--node-only]
#
# Python packages install into benchmark/competitive/.venv (gitignored);
# Node packages install into benchmark/competitive/.competitors (gitignored).
# The harness never writes to any installed package directory.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV="$ROOT/.venv"
NODE_DIR="$ROOT/.competitors"
REQ="$ROOT/competitors/requirements-python.txt"
PKG="$ROOT/competitors/package.json"
MODE="${1:-both}"

install_python() {
  echo "==> Python competitor environment: $VENV"
  if command -v uv >/dev/null 2>&1; then
    uv venv --python "${BENCH_PYTHON_VERSION:-3.12}" "$VENV" >/dev/null 2>&1 \
      || uv venv "$VENV" >/dev/null 2>&1 \
      || { echo "WARNING: could not create venv with uv"; return 1; }
    local PIP=(uv pip install --python "$VENV/bin/python")
  else
    "${BENCH_PYTHON_BOOTSTRAP:-python3}" -m venv "$VENV" \
      || { echo "WARNING: could not create venv"; return 1; }
    local PIP=("$VENV/bin/python" -m pip install)
  fi
  while IFS= read -r line; do
    case "$line" in
      ''|'#'*) continue ;;
    esac
    echo "  installing $line"
    "${PIP[@]}" "$line" >/dev/null 2>&1 \
      || echo "  WARNING: failed to install $line (lane will be skipped)"
  done < "$REQ"
  echo "  Done: $VENV/bin/python"
}

install_node() {
  echo "==> Node competitor environment: $NODE_DIR"
  mkdir -p "$NODE_DIR"
  cp "$PKG" "$NODE_DIR/package.json"
  if (cd "$NODE_DIR" && npm install --no-audit --no-fund); then
    echo "  Done: $NODE_DIR/node_modules"
  else
    echo "  WARNING: npm install failed (Node lanes will be skipped)"
  fi
}

case "$MODE" in
  --python-only) install_python ;;
  --node-only) install_node ;;
  both|"")
    install_python
    install_node
    ;;
  *)
    echo "Usage: $0 [--python-only|--node-only]" >&2
    exit 2
    ;;
esac
