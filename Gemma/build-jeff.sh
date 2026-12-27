#!/bin/bash
# Build AgentJeff, the native Neural Engine helper for the Jeff chooser. No Python at run time.
# Engine and tokenizer come from the sibling System 1 checkout; nothing is written there.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
system1="${SYSTEM1_ANE_DIR:-$here/../../system1-ane}"
src="$system1/ios/System1Tetris/Sources"
out="${1:-$here/../build/cc-worker}"
work="${DERIVED_FILE_DIR:-$out}/JeffObjects"
[[ -f "$src/JeffEngine.swift" && -f "$src/Tokenizer.swift" ]] || { echo "warning: Skipping AgentJeff: System 1 sources not found."; exit 0; }
mkdir -p "$work" "$out/Helpers"
export MACOSX_DEPLOYMENT_TARGET=27.0
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
xcrun swiftc -swift-version 5 -O -parse-as-library -target arm64-apple-macos27.0 -module-cache-path "$work/modules" \
    "$here/JeffWorker.swift" "$src/JeffEngine.swift" "$src/Tokenizer.swift" -framework CoreAI -o "$out/Helpers/AgentJeff"
codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --options runtime --timestamp=none "$out/Helpers/AgentJeff"
echo "$out/Helpers/AgentJeff"
