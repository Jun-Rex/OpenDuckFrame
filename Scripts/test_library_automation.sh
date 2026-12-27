#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
src=Apps/Mac/LibraryAutomation
compile=(xcrun swiftc -swift-version 6 -strict-concurrency=minimal -target arm64-apple-macosx14.0)
for unit in Intake Publisher Render; do
    "${compile[@]}" "$src/Library$unit.swift" "Scripts/Library${unit}Tests.swift" -o "$work/$unit"
    "$work/$unit"
done
"${compile[@]}" Apps/Mac/CLI/{Destination,Download}.swift Scripts/LibraryHTTPTests.swift -o "$work/http"
"$work/http"
"${compile[@]}" Apps/Mac/CLI/JobStore.swift "$src"/*.swift Scripts/LibraryWorkerTests.swift -o "$work/odf"
mkdir "$work/home"
home="$(cd "$work/home" && pwd -P)"
HOME="$home" CFFIXED_USER_HOME="$home" ODF_LIBRARY_TEST_HOME="$home" "$work/odf"

mkdir "$work/tracks" "$work/tracks/home"
"${compile[@]}" Apps/Mac/CLI/JobStore.swift "$src"/*.swift Apps/Mac/UI/SubtitleAutoload.swift \
    Modules/Captions/CaptionSRT.swift Scripts/LibraryTrackTests.swift -o "$work/tracks/odf"
home="$(cd "$work/tracks/home" && pwd -P)"
HOME="$home" CFFIXED_USER_HOME="$home" ODF_LIBRARY_TEST_HOME="$home" "$work/tracks/odf"
