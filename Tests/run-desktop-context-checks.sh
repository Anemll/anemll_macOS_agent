#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos13.0" -module-cache-path build/cc-modules \
  AnemllAgentHost/Voice*.swift AnemllAgentHost/DesktopContext.swift Tests/DesktopContextChecks.swift \
  -o build/desktop-context-checks
build/desktop-context-checks "$@"
