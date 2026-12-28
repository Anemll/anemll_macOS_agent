#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
anemll_test_dir="$(mktemp -d)"
trap 'rm -rf -- "$anemll_test_dir"' EXIT
arch="$(uname -m)"

xcrun swiftc -target "$arch-apple-macos27.0" \
  -module-cache-path "$anemll_test_dir/module-cache" \
  AnemllAgentHost/ActionCoordinator.swift \
  AnemllAgentHost/WindowBinding.swift \
  AnemllAgentHost/VoiceVisibility.swift AnemllAgentHost/AgentPointer.swift \
  AnemllAgentHost/AutomationInput.swift \
  AnemllAgentHost/CaptureImage.swift \
  AnemllAgentHost/LocalHTTPServer.swift \
  AnemllAgentHost/ScreenAndInput.swift \
  AnemllAgentHost/ScreenCaptureBackend.swift \
  Tests/ControlChecks.swift \
  -o "$anemll_test_dir/control-checks"

"$anemll_test_dir/control-checks"
