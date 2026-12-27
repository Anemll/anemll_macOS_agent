#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -D COMMAND_PANEL_TESTS -target "$(uname -m)-apple-macos13.0" \
  -module-cache-path build/cc-modules AnemllAgentHost/Voice*.swift Tests/ToolbarDescriptionChecks.swift \
  -o build/toolbar-description-checks
build/toolbar-description-checks "${1:?Supply the host app bundle}"
