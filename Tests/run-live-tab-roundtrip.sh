#!/bin/bash
# Tests/run-live-tab-roundtrip.sh --switch-and-restore [unique-title-fragment]
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -D COMMAND_PANEL_TESTS -target "$(uname -m)-apple-macos13.0" -module-cache-path build/cc-modules \
  AnemllAgentHost/{AgentPointer,WindowBinding,WindowObservationCache,ScreenAndInput,CaptureImage,ScreenCaptureBackend}.swift \
  AnemllAgentHost/{ActionCoordinator,CursorOverlay,DesktopContext,DesktopWorldModel,PageContext,PanelTabController}.swift \
  AnemllAgentHost/Voice*.swift Tests/LiveTabRoundTrip.swift -o build/live-tab-roundtrip
build/live-tab-roundtrip "$@"
