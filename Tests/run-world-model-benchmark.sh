#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -O -swift-version 5 -D COMMAND_PANEL_TESTS -module-cache-path build/cc-modules \
  AnemllAgentHost/Voice*.swift Tests/WorldModelBenchmark.swift -o build/world-model-benchmark
build/world-model-benchmark "$@"
