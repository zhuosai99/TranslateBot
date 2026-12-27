#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

BUILD_MODE="debug"
WATCH_MODE=0
NO_LAUNCH=0

usage() {
  cat <<'USAGE'
Usage: ./scripts/reload.sh [OPTIONS]

Rebuild dist/TranslateBot.app, gracefully stop any running TranslateBotApp,
and relaunch it.

Options:
  --debug      Fast incremental debug build (default)
  --release    Optimized release build
  --watch      Watch Sources/ and Package.swift (300ms debounce) and auto-reload
  --no-launch  Build and stop existing instance only, do not relaunch
  -h, --help   Show this help message
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --debug)
      BUILD_MODE="debug"
      shift
      ;;
    --release)
      BUILD_MODE="release"
      shift
      ;;
    --watch)
      WATCH_MODE=1
      shift
      ;;
    --no-launch)
      NO_LAUNCH=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

stop_running_app() {
  if ! pgrep -x TranslateBotApp >/dev/null 2>&1; then
    return 0
  fi

  echo "==> Gracefully stopping running TranslateBotApp..."
  pkill -TERM -x TranslateBotApp 2>/dev/null || true

  # Wait up to 1.5s for clean translator.shutdown()
  local attempts=0
  while (( attempts < 15 )); do
    if ! pgrep -x TranslateBotApp >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.1
    attempts=$((attempts + 1))
  done

  if pgrep -x TranslateBotApp >/dev/null 2>&1; then
    echo "==> Process did not exit within 1.5s; sending SIGKILL..."
    pkill -KILL -x TranslateBotApp 2>/dev/null || true
  fi
}

run_reload_once() {
  "$ROOT_DIR/scripts/build-app.sh" "--$BUILD_MODE"
  stop_running_app

  if [[ "$NO_LAUNCH" -eq 1 ]]; then
    echo "==> Reload build complete (--no-launch)."
    return 0
  fi

  echo "==> Launching $ROOT_DIR/dist/TranslateBot.app..."
  open "$ROOT_DIR/dist/TranslateBot.app"
  echo "==> Reload complete."
}

if [[ "$WATCH_MODE" -eq 0 ]]; then
  run_reload_once
  exit 0
fi

echo "==> Starting watch mode ($BUILD_MODE) on Sources/ and Package.swift (Ctrl+C to stop)..."
run_reload_once || true

CHILD_ARGS=("--$BUILD_MODE")
if [[ "$NO_LAUNCH" -eq 1 ]]; then
  CHILD_ARGS+=("--no-launch")
fi

exec python3 - "$ROOT_DIR" "$ROOT_DIR/scripts/reload.sh" "${CHILD_ARGS[@]}" <<'PY'
import os
import subprocess
import sys
import time

root_dir = sys.argv[1]
reload_script = sys.argv[2]
child_args = sys.argv[3:]

sources_dir = os.path.join(root_dir, "Sources")
package_swift = os.path.join(root_dir, "Package.swift")

POLL_INTERVAL = 0.15
DEBOUNCE_SECONDS = 0.30


def take_snapshot():
    snap = {}
    if os.path.exists(package_swift):
        try:
            st = os.stat(package_swift)
            snap["Package.swift"] = (st.st_mtime_ns, st.st_size)
        except OSError:
            pass

    if os.path.isdir(sources_dir):
        for dirpath, dirnames, filenames in os.walk(sources_dir):
            dirnames[:] = [d for d in dirnames if not d.startswith(".")]
            for name in filenames:
                if name.startswith("."):
                    continue
                full = os.path.join(dirpath, name)
                rel = os.path.relpath(full, root_dir)
                try:
                    st = os.stat(full)
                    snap[rel] = (st.st_mtime_ns, st.st_size)
                except OSError:
                    pass
    return snap


last_snapshot = take_snapshot()
pending_change_time = None

try:
    while True:
        time.sleep(POLL_INTERVAL)
        current = take_snapshot()
        if current != last_snapshot:
            last_snapshot = current
            pending_change_time = time.monotonic()
            continue

        if pending_change_time is not None and (time.monotonic() - pending_change_time) >= DEBOUNCE_SECONDS:
            pending_change_time = None
            print("\n==> File change detected, rebuilding & reloading...", flush=True)
            rc = subprocess.call([reload_script, *child_args])
            if rc != 0:
                print(f"==> Reload failed (exit {rc}); watching for next change...", flush=True)
            last_snapshot = take_snapshot()
except KeyboardInterrupt:
    print("\n==> Watch mode stopped.", flush=True)
PY
