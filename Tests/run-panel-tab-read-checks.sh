#!/bin/bash
# Example: Tests/run-panel-tab-read-checks.sh com.apple.Safari "unique title fragment"
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos13.0" -module-cache-path build/cc-modules \
  AnemllAgentHost/{AgentPointer,WindowBinding,WindowObservationCache,ScreenAndInput,CaptureImage,ScreenCaptureBackend}.swift \
  AnemllAgentHost/{ActionCoordinator,CursorOverlay,DesktopContext,DesktopWorldModel,PageContext,PanelTabController}.swift \
  AnemllAgentHost/Voice*.swift Tests/PanelTabReadChecks.swift -o build/panel-tab-read-checks
build/panel-tab-read-checks "$@"
