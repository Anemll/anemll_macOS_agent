#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
xcrun swiftc -target "$(uname -m)-apple-macos13.0" -module-cache-path "$work/modules" \
    AnemllAgentHost/ActionCoordinator.swift Tests/ActionCoordinatorChecks.swift -o "$work/check"
"$work/check"
