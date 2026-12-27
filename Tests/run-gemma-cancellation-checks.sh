#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos13.0" -module-cache-path build/cc-modules \
  AnemllAgentHost/Voice{Command,Endpoint}.swift Tests/GemmaCancellationChecks.swift \
  -o build/gemma-cancellation-checks
build/gemma-cancellation-checks "$@"
