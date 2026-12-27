#!/bin/bash
# Tests/run-live-page-roundtrip.sh --read|--navigate-and-restore HELPERS SPEECH_FIXTURE
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -D COMMAND_PANEL_TESTS -target "$(uname -m)-apple-macos13.0" -module-cache-path build/cc-modules \
  AnemllAgentHost/{AgentPointer,WindowBinding,WindowObservationCache,ScreenAndInput,CaptureImage,ScreenCaptureBackend}.swift \
  AnemllAgentHost/{ActionCoordinator,CursorOverlay,DesktopContext,DesktopWorldModel,PageContext,PanelTabController}.swift \
  AnemllAgentHost/Voice*.swift Tests/LivePageRoundTrip.swift -o build/live-page-roundtrip
build/live-page-roundtrip "$@"
