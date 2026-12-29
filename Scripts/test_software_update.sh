#!/bin/bash
# Exercise the real callbacks with an isolated defaults domain and no updater or network.
set -euo pipefail
cd "$(dirname "$0")/.."
dir="$(mktemp -d)"
domain="org.openduckframe.update-tests.$(uuidgen)"
cleanup() {
    # cfprefsd can create a plist outside CFFIXED_USER_HOME.
    /usr/bin/defaults delete "$domain" >/dev/null 2>&1 || true
    rm -rf "$dir"
}
trap cleanup EXIT
mkdir -p "$dir/home/Library/Preferences" "$dir/Probe.app/Contents/MacOS"
export CFFIXED_USER_HOME="$dir/home"
cat Apps/Mac/UI/SoftwareUpdate.swift Scripts/tests/SoftwareUpdateTests.swift >"$dir/Probe.swift"
xcrun swiftc -swift-version 6 -parse-as-library "$dir/Probe.swift" -o "$dir/Probe.app/Contents/MacOS/Probe"
info="$dir/Probe.app/Contents/Info.plist"
plutil -create xml1 "$info"
plutil -insert CFBundleIdentifier -string "$domain" "$info"
plutil -insert CFBundleExecutable -string Probe "$info"
plutil -insert CFBundleVersion -string 51 "$info"
plutil -insert CFBundleShortVersionString -string 1.2.3 "$info"
plutil -insert SUEnableAutomaticChecks -bool YES "$info"
plutil -insert SUScheduledCheckInterval -integer 14400 "$info"
"$dir/Probe.app/Contents/MacOS/Probe" unconfigured
plutil -insert SUFeedURL -string https://example.invalid/appcast.xml "$info"
plutil -insert SUPublicEDKey -string fixture "$info"
"$dir/Probe.app/Contents/MacOS/Probe" configured
