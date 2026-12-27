#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
anemll_test_dir="$(mktemp -d)"
trap 'rm -rf -- "$anemll_test_dir"' EXIT
xcrun swiftc -target "$(uname -m)-apple-macos13.0" \
  -module-cache-path "$anemll_test_dir/module-cache" \
  AnemllAgentHost/VoiceVisibility.swift AnemllAgentHost/{ActionCoordinator,WindowBinding,AgentPointer,AutomationInput,CaptureImage,CursorOverlay,LocalHTTPServer,ScreenAndInput,ScreenCaptureBackend}.swift \
  Tests/OverlayChecks.swift -o "$anemll_test_dir/overlay-checks"
"$anemll_test_dir/overlay-checks"
