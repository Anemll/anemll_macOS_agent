#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
xcrun swiftc -target "$(uname -m)-apple-macos27.0" -module-cache-path "$work/modules" \
    AnemllAgentHost/VoiceVisibility.swift AnemllAgentHost/{ActionCoordinator,WindowBinding,AgentPointer,AutomationInput}.swift \
    AnemllAgentHost/{CaptureImage,LocalHTTPServer,ScreenAndInput,ScreenCaptureBackend}.swift \
    Tests/ClientGrantChecks.swift -o "$work/check"
"$work/check"
