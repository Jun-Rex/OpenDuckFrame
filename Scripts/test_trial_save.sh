#!/bin/bash
# File-only checks. Never touch a real movie, save panel or export queue.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
ui=Apps/Mac/UI/Enhancement
cat > "$work/main.swift" <<'SWIFT'
import Foundation

final class SPOfflineMediaInfo {}
enum SPOfflineUpscale: Int { case none = 0 }
enum SPOfflineCleanup { case none, noise, lightNoise, compression }
enum SPOfflineBitrate { case high, medium, low }

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let folder = root.appendingPathComponent("trial", isDirectory: true)
let nested = folder.appendingPathComponent("nested", isDirectory: true)
let linked = root.appendingPathComponent("alias", isDirectory: true)
let fm = FileManager.default
try fm.createDirectory(at: nested, withIntermediateDirectories: true)
try fm.createSymbolicLink(at: linked, withDestinationURL: folder)
let source = root.appendingPathComponent("original.mp4")
let original = Data("original".utf8)
try original.write(to: source)
let clip = folder.appendingPathComponent("trial.mp4")
let enhanced = Data("enhanced".utf8)
try enhanced.write(to: clip)
let target = root.appendingPathComponent("sample.mp4")
func save(_ url: URL, _ mark: String? = nil) throws {
    try ExportTrialFile.save(clip, to: url, sources: [source], replacing: mark)
}
func reject(_ url: URL, _ reason: ExportTrialFile.Failure, _ mark: String? = nil) throws {
    do { try save(url, mark); fatalError("unexpected save") }
    catch let error as ExportTrialFile.Failure { precondition(error == reason) }
}

try save(target)
precondition(fm.contentsEqual(atPath: clip.path, andPath: target.path))
try reject(source, .original, OfflineExportName.mark(source))
let hardLink = root.appendingPathComponent("linked.mp4")
try fm.linkItem(at: source, to: hardLink)
try reject(hardLink, .original, OfflineExportName.mark(hardLink))
for temp in [folder, linked, nested] {
    try reject(temp.appendingPathComponent("would-disappear.mp4"), .temporaryFolder)
}
let before = OfflineExportName.mark(target)!
try Data("different file".utf8).write(to: target, options: .atomic)
try reject(target, .changed)
try reject(target, .changed, before)
precondition(fm.contents(atPath: target.path) == Data("different file".utf8))
try save(target, OfflineExportName.mark(target))
try fm.removeItem(at: folder)
precondition(fm.contents(atPath: target.path) == enhanced && fm.contents(atPath: source.path) == original)
let leftovers = try fm.contentsOfDirectory(atPath: root.path)
precondition(!leftovers.contains { $0.hasSuffix(".partial") })
print("Saved clip survives cleanup. Original, hard link, temporary directory, aliases and replacement checked.")
SWIFT
xcrun swiftc -swift-version 6 -target arm64-apple-macosx14.0 "$ui/OfflineExportName.swift" \
    "$ui/ExportTrialFile.swift" "$work/main.swift" -o "$work/save"
"$work/save" "$work"
