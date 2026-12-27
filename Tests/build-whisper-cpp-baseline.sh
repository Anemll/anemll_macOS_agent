#!/bin/bash
# Build against a local pinned whisper.cpp checkout. No network or model downloads.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
src="${ANEMLL_WHISPER_ROOT:-$here/../build/cc24/whisper.cpp}"
out="$1"
cli="$out/Helpers/WhisperCppBaseline"
lib="$src/out/ggml/src"
mkdir -p "$out/Helpers" "$out/Resources"
if [[ "${CC_WHISPER:-auto}" == NO || ! -f "$src/out/src/libwhisper.a" ]]; then
    if [[ "${CC_WHISPER:-auto}" == YES ]]; then
        echo "error: build whisper.cpp first. See Gemma/README.md." >&2
        exit 1
    fi
    rm -f "$cli" "$out/Resources/Whisper-LICENSE.txt"
    exit 0
fi
xcrun swiftc -swift-version 5 -O -parse-as-library -target arm64-apple-macos27.0 \
    -import-objc-header "$src/include/whisper.h" -Xcc "-I$src/ggml/include" \
    "$here/WhisperCppBaseline.swift" "$src/out/src/libwhisper.a" \
    "$lib/libggml.a" "$lib/libggml-cpu.a" "$lib/ggml-blas/libggml-blas.a" \
    "$lib/ggml-metal/libggml-metal.a" "$lib/libggml-base.a" \
    -lc++ -framework Accelerate -framework Metal -framework MetalKit -o "$cli"
cp "$src/LICENSE" "$out/Resources/Whisper-LICENSE.txt"
codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --options runtime --timestamp=none "$cli"
