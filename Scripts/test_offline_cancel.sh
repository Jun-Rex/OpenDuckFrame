#!/bin/bash
# Stops an export at several moments and fails if the process crashes or publishes a file.
# Timing decides which stage each stop hits, so a pass is not proof. The old code crashed in 2 of 6.
# Needs macOS 15.4 on a real Mac, for the system frame rate conversion, and a local movie of 10 seconds or more.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
MOVIE="${1:?usage: test_offline_cancel.sh MOVIE}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/out"
PROBE="$("$ROOT/Scripts/build_offline_probe.sh" | tail -1)"
for after in 0.8 1.4 2.1 2.9 3.6 4.7; do
  code=0
  "$PROBE" --in "$MOVIE" --out "$WORK/out/movie.mp4" --height 2160 --fps2x --cancel-after "$after" \
    > "$WORK/log" 2>&1 || code=$?
  if [[ $code -ne 1 ]] || ! grep -q '"error":12' "$WORK/log"; then
    echo "Stopping after ${after}s exited with $code instead of a clean cancellation:" >&2
    cat "$WORK/log" >&2
    exit 1
  fi
  [[ -z "$(ls -A "$WORK/out")" ]] || { echo "Stopping after ${after}s left files behind." >&2; exit 1; }
done
echo "Stopped exports end cleanly."
