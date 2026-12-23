#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
SRC=Modules/VideoEnhancement
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
xcrun clang++ -std=c++20 -fobjc-arc -mmacosx-version-min=14.0 -Wall -Wextra \
  "$SRC/Tests/SPOfflineThrottleTests.mm" "$SRC/Offline/SPOfflineThrottle.mm" \
  -framework Foundation -framework IOKit -o "$WORK/throttle"
"$WORK/throttle"
xcrun swiftc -swift-version 6 -target arm64-apple-macosx14.0 \
  Apps/Mac/CLI/{JobStore,Destination,Download}.swift "$SRC/Tests/ExportCommandTests.swift" -o "$WORK/logic"
"$WORK/logic" "$WORK"
