#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
xcrun swiftc -swift-version 6 -parse-as-library "$root/Apps/Mac/UI/VideoPlaylist.swift" \
    "$root/Modules/VideoEnhancement/Tests/SPVideoPlaylistTests.swift" -o "$tmp/test"
"$tmp/test"
