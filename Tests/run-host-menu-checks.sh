#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/cc19
sources=()
for file in AnemllAgentHost/*.swift; do
    case "$file" in */AnemllAgentHostApp.swift|*/AppDelegate.swift) continue ;; esac
    sources+=("$file")
done
xcrun swiftc -swift-version 5 -D HOST_MENU_TESTS -target "$(uname -m)-apple-macos13.0" \
  -module-cache-path build/cc-modules "${sources[@]}" Tests/HostMenuChecks.swift -o build/cc19/host-menu-checks
build/cc19/host-menu-checks "$@"
