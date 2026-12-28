#!/bin/bash
# Run from an isolated test root containing JeffV4, EmbeddingGemma2 and ForgeE2B.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
src=AnemllAgentHost/Gemma4Native
xcrun clang -mmacosx-version-min=27.0 -O3 -std=c17 -c "$src/gemma4_native.c" -o build/jeff-gemma.o
xcrun clang -mmacosx-version-min=27.0 -O3 -std=c17 -fno-math-errno -c "$src/vision.c" -o build/jeff-vision.o
xcrun swiftc -j 4 -O -swift-version 5 -target arm64-apple-macos27.0 -module-cache-path build/cc-modules \
  -import-objc-header AnemllAgentHost/Gemma4Native-Bridging-Header.h \
  AnemllAgentHost/{Voice*,CoreAIRuntime,AppUpdater}.swift "$src/CoreAIBridge.swift" \
  build/jeff-gemma.o build/jeff-vision.o -framework Accelerate Tests/JeffShadowBenchmark.swift \
  -o build/jeff-shadow-benchmark
if [[ "${1:-}" == "--build-only" ]]; then exit 0; fi
export JEFF_MODEL="$PWD/JeffV4" JEFF_BUILD="$PWD/JeffV4/coreai"
export ANEMLL_REMOTE_LAN_URL=http://127.0.0.1:8099
build/jeff-shadow-benchmark --jeff-v4 "$@"
