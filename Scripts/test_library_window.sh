#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 6 -strict-concurrency=minimal -target arm64-apple-macosx14.0 \
    Apps/Mac/CLI/JobStore.swift Apps/Mac/LibraryAutomation/LibraryService.swift \
    Apps/Mac/UI/{Localization,LibraryWindow}.swift Scripts/LibraryWindowTests.swift -o "$work/window"
mkdir "$work/home"
home="$(cd "$work/home" && pwd -P)"
HOME="$home" CFFIXED_USER_HOME="$home" ODF_LIBRARY_TEST_HOME="$home" "$work/window"
