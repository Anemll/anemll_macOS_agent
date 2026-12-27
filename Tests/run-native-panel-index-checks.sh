#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -module-cache-path build/cc-modules \
    AnemllAgentHost/Voice*.swift Tests/NativePanelIndexChecks.swift -o build/native-panel-index-checks
build/native-panel-index-checks "${1:-build/cc23/Build/Products/Debug/AnemllAgentHost.app}" "${@:2}"
