#!/usr/bin/env bash
#
# Usage:
#   ./serve.sh          Start the website (http://localhost:8000)
#   ./serve.sh on       Same as above
#   ./serve.sh off      Stop the website
#   ./serve.sh status   Check if running
#   ./serve.sh build    Build the static site into site/
#   ./serve.sh png NN-slug.md [...]
#                       Render mermaid blocks in the given chapter(s) to PNG
#                       under .mermaid-png/<slug>/NN-<hash>.png. Use these for
#                       visual review (text fits in shapes, no overlap, diagram
#                       content matches the surrounding prose).
#                       Pass --all instead of a chapter to render every chapter.
#
# Runtime selection:
#   SERVE_MODE=auto     (default) Use Docker if daemon is running, else local Python venv
#   SERVE_MODE=docker   Force Docker Compose mode
#   SERVE_MODE=local    Force local Python venv mode (.venv-book, macOS/Linux friendly)
#   PORT=8000           Override HTTP port for local mode (default: 8000)
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

VENV_DIR="$SCRIPT_DIR/.venv-book"
PID_FILE="$SCRIPT_DIR/.serve.pid"
LOG_FILE="$SCRIPT_DIR/.serve.log"
PORT="${PORT:-8000}"

detect_mode() {
  local requested="${SERVE_MODE:-auto}"
  case "$requested" in
    docker|local)
      echo "$requested"
      ;;
    auto)
      if command -v docker >/dev/null 2>&1 && \
         docker info >/dev/null 2>&1 && \
         docker compose version >/dev/null 2>&1; then
        echo "docker"
      else
        echo "local"
      fi
      ;;
    *)
      echo "Unsupported SERVE_MODE='$requested' (expected auto|docker|local)" >&2
      exit 1
      ;;
  esac
}

sync_docs_links() {
  mkdir -p "$SCRIPT_DIR/docs"
  local f name
  shopt -s nullglob
  # Prune stale symlinks inside docs/
  for f in "$SCRIPT_DIR"/docs/*; do
    if [ -L "$f" ] && [ ! -e "$f" ]; then
      rm -f "$f"
    fi
  done
  for f in "$SCRIPT_DIR"/[0-9]*.md "$SCRIPT_DIR"/[A-Z]-*.md "$SCRIPT_DIR"/index.md "$SCRIPT_DIR"/favicon.png "$SCRIPT_DIR"/llms.txt; do
    name="$(basename "$f")"
    ln -sf "../$name" "$SCRIPT_DIR/docs/$name"
  done
  shopt -u nullglob
  ln -sfn ../javascripts "$SCRIPT_DIR/docs/javascripts"
  ln -sfn ../stylesheets "$SCRIPT_DIR/docs/stylesheets"
}

find_python() {
  local candidate
  for candidate in "${PYTHON_BIN:-}" python3.12 python3.13 python3.14 python3; do
    [ -n "$candidate" ] || continue
    if command -v "$candidate" >/dev/null 2>&1; then
      echo "$candidate"
      return 0
    fi
  done
  echo "Error: python3 is required for local mode" >&2
  exit 1
}

ensure_venv() {
  if [ ! -x "$VENV_DIR/bin/python3" ]; then
    local py
    py="$(find_python)"
    echo "Creating local venv in $VENV_DIR using $py..."
    "$py" -m venv "$VENV_DIR"
    "$VENV_DIR/bin/python3" -m pip install --upgrade pip >/dev/null
  fi
}

ensure_site_deps() {
  ensure_venv
  if [ ! -x "$VENV_DIR/bin/properdocs" ]; then
    echo "Installing properdocs, mkdocs-material, pymdown-extensions into $VENV_DIR..."
    "$VENV_DIR/bin/pip" install --quiet properdocs mkdocs-material pymdown-extensions
  fi
}

ensure_png_deps() {
  ensure_venv
  if ! "$VENV_DIR/bin/python3" -c "import playwright, mkdocs_mermaid_renderer" >/dev/null 2>&1; then
    echo "Installing playwright and mkdocs-mermaid-renderer into $VENV_DIR..."
    "$VENV_DIR/bin/pip" install --quiet playwright ./mkdocs-mermaid-renderer
  fi
  if ! "$VENV_DIR/bin/python3" -c "
import os, sys
from playwright.sync_api import sync_playwright
with sync_playwright() as p:
    exe = p.chromium.executable_path
    sys.exit(0 if exe and os.path.exists(exe) else 1)
" >/dev/null 2>&1; then
    echo "Installing Playwright Chromium browser..."
    if [ "$(uname -s)" = "Linux" ] && command -v apt-get >/dev/null 2>&1; then
      "$VENV_DIR/bin/playwright" install --with-deps chromium
    else
      "$VENV_DIR/bin/playwright" install chromium
    fi
  fi
}

stop_local() {
  if [ -f "$PID_FILE" ]; then
    local pid
    pid="$(cat "$PID_FILE" 2>/dev/null || true)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      for _ in $(seq 1 10); do
        if ! kill -0 "$pid" 2>/dev/null; then
          break
        fi
        sleep 0.5
      done
      if kill -0 "$pid" 2>/dev/null; then
        kill -9 "$pid" 2>/dev/null || true
      fi
    fi
    rm -f "$PID_FILE"
  fi
}

MODE="$(detect_mode)"

case "${1:-on}" in
  on|start)
    if [ "$MODE" = "docker" ]; then
      docker compose down 2>/dev/null || true
      docker compose build serve
      docker compose up -d serve
    else
      stop_local
      sync_docs_links
      ensure_site_deps
      nohup "$VENV_DIR/bin/properdocs" serve -a "127.0.0.1:$PORT" >"$LOG_FILE" 2>&1 &
      echo $! >"$PID_FILE"
    fi
    echo -n "Waiting for site"
    for _ in $(seq 1 30); do
      if curl -s -o /dev/null "http://localhost:$PORT" 2>/dev/null; then
        echo ""
        echo "Website ready at http://localhost:$PORT ($MODE mode)"
        exit 0
      fi
      echo -n "."
      sleep 1
    done
    echo ""
    if [ "$MODE" = "docker" ]; then
      echo "Website started but may still be building (check: docker compose logs serve)"
    else
      echo "Website started but may still be building (check: $LOG_FILE)"
    fi
    ;;
  off|stop)
    if [ "$MODE" = "docker" ]; then
      docker compose down
    else
      stop_local
    fi
    echo "Website stopped"
    ;;
  status)
    if [ "$MODE" = "docker" ]; then
      docker compose ps serve
    else
      if [ -f "$PID_FILE" ]; then
        pid="$(cat "$PID_FILE" 2>/dev/null || true)"
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
          echo "Running locally (PID $pid) at http://localhost:$PORT"
          exit 0
        fi
      fi
      echo "Not running (local mode)"
    fi
    ;;
  build)
    if [ "$MODE" = "docker" ]; then
      docker compose run --rm --no-deps build-site
    else
      sync_docs_links
      ensure_site_deps
      "$VENV_DIR/bin/properdocs" build
    fi
    ;;
  png)
    shift
    if [ $# -eq 0 ]; then
      echo "Usage: $0 png NN-slug.md [NN-slug.md ...] | --all" >&2
      exit 1
    fi
    if [ "$MODE" = "docker" ]; then
      docker compose build serve >/dev/null
      docker compose run --rm --no-deps serve \
        python3 tools/render_mermaid_png.py "$@"
    else
      ensure_png_deps
      "$VENV_DIR/bin/python3" tools/render_mermaid_png.py "$@"
    fi
    echo "PNGs written under .mermaid-png/"
    ;;
  *)
    echo "Usage: $0 [on|off|status|build|png NN-slug.md]"
    exit 1
    ;;
esac
