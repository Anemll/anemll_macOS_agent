#!/bin/bash
# Optional real-window check. No activation, mouse events, or tab presses.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos13.0" -module-cache-path build/cc-modules \
    AnemllAgentHost/VoiceVisibility.swift AnemllAgentHost/{AgentPointer,WindowBinding,ScreenAndInput,CaptureImage,ScreenCaptureBackend}.swift \
    Tests/InspectTabState.swift -o build/inspect-tab-state
build/inspect-tab-state "$@"
