#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -D ANEMLL_ROW_FIXTURE -target "$(uname -m)-apple-macos13.0" -module-cache-path build/cc-modules \
  AnemllAgentHost/VoiceVisibility.swift AnemllAgentHost/{AgentPointer,WindowBinding,ScreenAndInput,CaptureImage,ScreenCaptureBackend}.swift \
  Tests/NativeRowChecks.swift -o build/native-row-checks
build/native-row-checks
