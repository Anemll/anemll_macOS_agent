#!/bin/bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
forge="${ANEMLL_FORGE_ROOT:-$here/../../anemll-forge-gemma-e2b}"
out="$1/Helpers/AgentWhisper"
mkdir -p "$1/Helpers"
xcrun swiftc -swift-version 5 -O -parse-as-library -target arm64-apple-macos27.0 \
    -Xcc -DACCELERATE_NEW_LAPACK -module-cache-path "${DERIVED_FILE_DIR:-$1}/WhisperModules" \
    "$here/WhisperWorker.swift" "$here/WhisperMel.swift" "$forge/coreai/swift_bridge/CoreAIBridge.swift" \
    -framework Accelerate "${@:2}" -o "$out"
codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --options runtime --timestamp=none "$out"
