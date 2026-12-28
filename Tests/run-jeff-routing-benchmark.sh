#!/bin/bash
# Native, read-only experiment. Optional JEFF_MODEL and JEFF_BUILD pin a v4 adapter.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
src=AnemllAgentHost/Gemma4Native
if [[ "${1:-}" != "--no-build" ]]; then
  xcrun clang -mmacosx-version-min=27.0 -O3 -std=c17 -c "$src/gemma4_native.c" -o build/route-gemma.o
  xcrun clang -mmacosx-version-min=27.0 -O3 -std=c17 -fno-math-errno -c "$src/vision.c" -o build/route-vision.o
  xcrun swiftc -j 4 -O -swift-version 5 -target arm64-apple-macos27.0 -module-cache-path build/cc-modules \
    -import-objc-header AnemllAgentHost/Gemma4Native-Bridging-Header.h \
    AnemllAgentHost/{Voice*,CoreAIRuntime,AppUpdater}.swift "$src/CoreAIBridge.swift" \
    build/route-gemma.o build/route-vision.o -framework Accelerate Tests/JeffRoutingBenchmark.swift \
    -o build/jeff-routing-benchmark
else
  shift
fi
if [[ "${1:-}" == "--build-only" ]]; then exit 0; fi
exec build/jeff-routing-benchmark --jeff-v4 "$@"
