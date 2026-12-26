#!/bin/bash
# Run the player's external subtitle decoding and ranking without a renderer or media session.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
{
    echo '#import <Foundation/Foundation.h>'
    sed -n '/^static NSString \*spExternalSubtitleText(/,/^}/p' Modules/MediaCore/Bridge/SPPlayerCore.mm |
        sed '1s/^static /extern "C" /'
} > "$tmp/reader.mm"
{
    echo '#import <Foundation/Foundation.h>'
    echo 'NSString *spExternalSubtitleText(NSData *data);'
} > "$tmp/reader.h"
xcrun clang++ -std=c++17 -fobjc-arc -c "$tmp/reader.mm" -o "$tmp/reader.o"
xcrun swiftc -swift-version 6 -parse-as-library -import-objc-header "$tmp/reader.h" "$tmp/reader.o" -lc++ \
    Apps/Mac/UI/SubtitleAutoload.swift Modules/Captions/CaptionSRT.swift \
    Modules/VideoEnhancement/Tests/SPSubtitleAutoloadTests.swift -o "$tmp/test"
"$tmp/test"
