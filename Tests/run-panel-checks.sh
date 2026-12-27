#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -D COMMAND_PANEL_TESTS -module-cache-path build/cc-modules \
  AnemllAgentHost/Voice*.swift AnemllAgentHost/CommandPanel.swift Tests/CommandPanelChecks.swift -o build/panel-checks
build/panel-checks "${1:-build/CC/Build/Products/Debug/AnemllAgentHost.app}" "${@:2}"
