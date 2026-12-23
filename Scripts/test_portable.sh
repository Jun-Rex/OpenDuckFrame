#!/bin/bash
# The tests that need no Mac. The repository check runs them on Linux for every change.
set -euo pipefail
cd "$(dirname "$0")"
# Without Xcode, use the compiler on the PATH.
command -v xcrun >/dev/null || { xcrun() { "$@"; }; export -f xcrun; }
run() {
  if output="$(bash "test_$1.sh" 2>&1)"; then echo "$1 passed"; else echo "$1 FAILED"; tail -30 <<< "$output"; return 1; fi
}
export -f run
printf '%s\n' air_beta_sizing air_window_optimization avc_scan_history display_match file_display_match file_pacing \
  live_display_queue output_geometry presentation_budget presentation_order shared_geometry untimed_presentation |
  xargs -P 4 -I{} bash -c 'run {}'
