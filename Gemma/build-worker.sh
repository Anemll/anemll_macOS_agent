#!/bin/bash
# Build just the inference worker. Never write to the Forge source tree.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
forge="${ANEMLL_FORGE_ROOT:-$here/../../anemll-forge-gemma-e2b}"
gemma="$forge/research/qwen4/ios_qwen4_verify/GemmaE2B"
deps="${ANEMLL_SENTENCEPIECE_DEPS:-$gemma/build/deps}"
sp="$deps/sentencepiece-0.2.1/sentencepiece"
lib="$deps/sp-build/src/libsentencepiece.a"
out="${1:-$here/../build/cc-worker}"
work="${DERIVED_FILE_DIR:-$out}/GemmaObjects"
worker="$out/Helpers/AgentGemma"
# Clear stale resources when rebuilding a previous experimental app in place.
rm -f "$out/Resources/speech.py" "$out/Resources/SpeechRuntime.path"
if [[ "${CC_GEMMA:-auto}" == NO || "$(uname -m)" != arm64 || ! -f "$gemma/gemma4_native.c" || ! -f "$lib" || "$(xcrun --sdk macosx --show-sdk-version | cut -d. -f1)" -lt 27 ]]; then
    if [[ "${CC_GEMMA:-auto}" == YES ]]; then
        echo 'error: Gemma requires Apple silicon, macOS SDK 27, Forge E2B and its SentencePiece build. See Gemma/README.md.' >&2
        exit 1
    fi
    if [[ -f "$worker" ]]; then rm -f "$worker"; fi
    if [[ -f "$out/Helpers/AgentLabels" ]]; then rm -f "$out/Helpers/AgentLabels"; fi
    if [[ -f "$out/Helpers/AgentWhisper" ]]; then rm -f "$out/Helpers/AgentWhisper"; fi
    if [[ -f "$out/Helpers/AgentJeff" ]]; then rm -f "$out/Helpers/AgentJeff"; fi
    echo "warning: Skipping local Gemma worker. See Gemma/README.md."
    exit 0
fi
mkdir -p "$work" "$out/Helpers" "$out/Resources"
export MACOSX_DEPLOYMENT_TARGET=27.0
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
bridge="$forge/coreai/swift_bridge/CoreAIBridge.swift"
for input in "$gemma/gemma4_native.c" "$gemma/gemma4_native.h" "$gemma/tokenizer.cc" "$bridge" "$lib" "$here/main.swift" "$here/build-worker.sh"; do
    if [[ ! -x "$worker" || ! -f "$work/tokenizer.o" || "$input" -nt "$worker" ]]; then
        xcrun clang -arch arm64 -std=c17 -O3 -c "$gemma/gemma4_native.c" -o "$work/gemma.o"
        xcrun clang++ -arch arm64 -std=c++17 -O3 -I"$sp/src" -c "$gemma/tokenizer.cc" -o "$work/tokenizer.o"
        xcrun swiftc -swift-version 5 -O -target arm64-apple-macos27.0 -module-cache-path "$work/modules" \
            -import-objc-header "$gemma/gemma4_native.h" "$here/main.swift" "$bridge" \
            "$work/gemma.o" "$work/tokenizer.o" "$lib" -lc++ -framework Accelerate -o "$worker"
        break
    fi
done
cp "$forge/LICENSE" "$out/Resources/Forge-LICENSE.txt"
cp "$sp/LICENSE" "$out/Resources/SentencePiece-LICENSE.txt"
cp "$gemma/Apache-2.0.txt" "$out/Resources/Gemma-runtime-LICENSE.txt"
codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --options runtime --timestamp=none "$worker"

# Stage-5 Phase C: Whisper, Labels (EmbeddingGemma 2), and Jeff all run directly
# in-process on Core AI / Apple Neural Engine inside AnemllAgentHost
# (VoiceWhisperCoreAI.swift, VoiceLabelsCoreAI.swift, VoiceJeffCoreAI.swift).
# Remove any stale separate helper binaries so zero child helpers are spawned.
rm -f "$out/Helpers/AgentLabels" "$out/Helpers/AgentWhisper" "$out/Helpers/AgentJeff"
