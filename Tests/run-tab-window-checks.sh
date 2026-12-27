#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -D ANEMLL_TAB_FIXTURE -D COMMAND_PANEL_TESTS -target "$(uname -m)-apple-macos13.0" -module-cache-path build/cc-modules \
  AnemllAgentHost/{AgentPointer,WindowBinding,WindowObservationCache,ScreenAndInput,CaptureImage,ScreenCaptureBackend}.swift \
  AnemllAgentHost/{ActionCoordinator,CursorOverlay,DesktopContext,DesktopWorldModel,PageContext,PanelTabController}.swift \
  AnemllAgentHost/Voice*.swift Tests/{TabWindow,TabFlow}Checks.swift -o build/tab-window-checks
build/tab-window-checks "$@"
