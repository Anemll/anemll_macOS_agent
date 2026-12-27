#!/bin/bash
# Structure-only profile of running apps' focused windows. Optional argument: one app name.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos13.0" -module-cache-path build/cc-modules \
    -parse-as-library Tests/AXProfile.swift -o build/ax-profile
build/ax-profile "$@"
