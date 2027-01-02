#!/bin/bash
# Run --cpu in a VM. --color needs Metal, --export also needs FRC and VT encoding.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
SRC="$ROOT/Modules/VideoEnhancement"
source "$ROOT/Scripts/lib/offline_sources.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
case "${1:-}" in
  --cpu|--color|--export|"") ;;
  *) echo "usage: $0 [--cpu|--color|--export]" >&2; exit 2 ;;
esac
if [[ -z "${1:-}" || "$1" == --cpu ]]; then
  xcrun clang++ -std=c++20 -fobjc-arc -mmacosx-version-min=14.0 -Wall -Wextra \
    "$SRC/Tests/SPOfflineDynamicTests.mm" "${OFFLINE_SOURCES[@]}" \
    "$SRC"/Offline/SPOffline{Render,Frames,Clean,Detail,Throttle}.mm \
    -framework Foundation -framework CoreGraphics -framework AVFoundation -framework CoreMedia -framework CoreVideo \
    -framework VideoToolbox -framework Accelerate -framework CoreML -framework IOKit -o "$WORK/test"
fi
if [[ "${1:-}" != --cpu ]]; then
  bash "$ROOT/Scripts/build_offline_probe.sh" "$WORK/probe"
  xcrun clang++ -std=c++20 -fobjc-arc -mmacosx-version-min=14.0 -Wno-deprecated-declarations \
    "$SRC/Tests/SPOfflineJoinedFixture.mm" -framework Foundation -framework CoreMedia -framework AVFoundation -o "$WORK/join"
fi
cd "$WORK"
python3 "$SRC/Tests/offline_dynamic.py" "$@"
