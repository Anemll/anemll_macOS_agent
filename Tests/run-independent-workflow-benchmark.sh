#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build build/cc-modules

BIN="build/independent-workflow-benchmark"
src="AnemllAgentHost/Gemma4Native"

NO_BUILD=0
PASS_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-build) NO_BUILD=1; shift ;;
    *) PASS_ARGS+=("$1"); shift ;;
  esac
done

if [[ "$NO_BUILD" -eq 0 ]]; then
  xcrun clang -mmacosx-version-min=27.0 -O3 -std=c17 -c "$src/gemma4_native.c" -o build/ind-gemma.o
  xcrun clang -mmacosx-version-min=27.0 -O3 -std=c17 -fno-math-errno -c "$src/vision.c" -o build/ind-vision.o
  xcrun swiftc -j 4 -O -swift-version 5 -target arm64-apple-macos27.0 \
    -module-cache-path build/cc-modules \
    -import-objc-header AnemllAgentHost/Gemma4Native-Bridging-Header.h \
    AnemllAgentHost/{Voice*,CoreAIRuntime,AppUpdater}.swift "$src/CoreAIBridge.swift" \
    build/ind-gemma.o build/ind-vision.o -framework Accelerate \
    Tests/IndependentWorkflowBenchmark.swift \
    -o "$BIN"
fi

exec "$BIN" --jeff-v4 ${PASS_ARGS[@]+"${PASS_ARGS[@]}"}
