#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -D COMMAND_PANEL_TESTS -module-cache-path build/cc-modules \
  AnemllAgentHost/Voice*.swift Tests/GemmaCancellationChecks.swift \
  -o build/gemma-cancellation-checks
build/gemma-cancellation-checks "$@"
