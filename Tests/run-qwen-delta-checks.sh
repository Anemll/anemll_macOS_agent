#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos13.0" -module-cache-path build/cc-modules \
  AnemllAgentHost/VoiceQwenAdvisor.swift Tests/QwenDeltaChecks.swift -o build/qwen-delta-checks
build/qwen-delta-checks "$@"
