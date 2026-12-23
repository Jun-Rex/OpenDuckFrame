#!/bin/bash
# Compiles the bundled models an export uses into the given folder, next to a tool that runs them.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
for name in ArtCNN_C4F32 ODFCompression; do
rm -rf "$1/$name.mlmodelc"
/usr/bin/swift - "$ROOT/Apps/Mac/Resources/Models/$name.mlpackage" "$1/$name.mlmodelc" <<'SWIFT'
import CoreML
let paths = CommandLine.arguments.suffix(2).map { URL(fileURLWithPath: $0) }
try FileManager.default.moveItem(at: MLModel.compileModel(at: paths[0]), to: paths[1])
SWIFT
done
