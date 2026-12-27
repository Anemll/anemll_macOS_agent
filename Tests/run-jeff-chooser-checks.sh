#!/bin/bash
# Offline by default. --live asks v2 on loopback 8797. Add --jeff-seed for 8796.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -D COMMAND_PANEL_TESTS -swift-version 5 -target "$(uname -m)-apple-macos13.0" -module-cache-path build/cc-modules \
    AnemllAgentHost/VoiceJeff.swift AnemllAgentHost/VoiceJeffCoreAI.swift Tests/JeffChooserChecks.swift -o build/jeff-chooser-checks
build/jeff-chooser-checks "$@"
