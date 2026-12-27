#!/bin/bash
set -euo pipefail

# Default checks are headless. --memory adds Vision on generated pixels.
# --fixture also benchmarks our nonactivating panel on macOS 15 or later.
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
xcrun swiftc -O -whole-module-optimization -target "$(uname -m)-apple-macos13.0" \
    -module-cache-path "$work/modules" \
    AnemllAgentHost/VoiceVisibility.swift AnemllAgentHost/{WindowBinding,AgentPointer,CaptureImage,ScreenAndInput,ScreenCaptureBackend}.swift \
    Tests/CaptureChecks.swift -o "$work/check"
"$work/check" "$@"
