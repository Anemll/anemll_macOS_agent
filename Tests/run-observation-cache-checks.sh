#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos27.0" -module-cache-path build/cc-modules \
  AnemllAgentHost/VoiceVisibility.swift AnemllAgentHost/{AgentPointer,WindowBinding,WindowObservationCache,ScreenAndInput,CaptureImage,ScreenCaptureBackend}.swift \
  Tests/WindowObservationCacheChecks.swift -o build/observation-cache-checks
build/observation-cache-checks
