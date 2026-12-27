#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos13.0" -module-cache-path build/cc-modules \
  AnemllAgentHost/{AgentPointer,WindowBinding,WindowObservationCache,ScreenAndInput,CaptureImage,ScreenCaptureBackend}.swift \
  AnemllAgentHost/{ActionCoordinator,CursorOverlay,DesktopContext,DesktopWorldModel,PageContext,PanelTabController}.swift \
  AnemllAgentHost/Voice*.swift Tests/QwenContextChecks.swift -o build/qwen-context-checks
build/qwen-context-checks "$@"
