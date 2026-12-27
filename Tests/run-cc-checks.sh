#!/bin/bash
# Offline checks. Opt-in hardware, temporary AppKit windows and Pi PTY checks
# are documented separately in docs/CC-build19.md.
set -euo pipefail
cd "$(dirname "$0")/.."
plutil -lint AnemllAgentHost.xcodeproj/project.pbxproj AnemllAgentHost/Info.plist
for check in action grant control window-binding observation-cache voice desktop-context gemma-cancellation capture; do
    echo "Running $check checks"
    "Tests/run-$check-checks.sh"
done
node --test Tests/pi-*.test.mjs
