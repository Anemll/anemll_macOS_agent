#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos13.0" -module-cache-path build/cc-modules \
  AnemllAgentHost/VoiceVisibility.swift AnemllAgentHost/{AgentPointer,WindowBinding,ScreenAndInput,CaptureImage,ScreenCaptureBackend}.swift \
  Tests/WindowBindingChecks.swift -o build/window-binding-checks
build/window-binding-checks
