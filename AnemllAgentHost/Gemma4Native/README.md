# Gemma4Native — In-Process Core AI Runtime for Gemma 4 E2B + Vision

Self-contained ANEMLL runtime sources compiled directly into `AnemllAgentHost` by Xcode (Apple Silicon, macOS 27+ SDK, zero Python and zero C++ SentencePiece dependency).

## Files

| File | Role |
|---|---|
| `gemma4_native.h` | Public C ABI imported via `AnemllAgentHost/Gemma4Native-Bridging-Header.h` (`g4_open`, `g4_stream`, `g4_stream_vision`, `g4_vision`, `g4_close`). |
| `gemma4_native.c` | Native C17/NEON Gemma 4 E2B decode/prefill/speculative tree8 loop calling the Swift Core AI bridge. |
| `vision.c` | Native Accelerate INT8 visual encoder (`vision.g4`) producing visual token embeddings for `InProcessGemmaVision`. |
| `CoreAIBridge.swift` | Swift C-ABI bridge (`@_cdecl`) over Apple's native `CoreAI` and `IOSurface` frameworks. |

Tokenization is handled in pure Swift by `GemmaSentencePieceBPE` (`AnemllAgentHost/VoiceLabelsCoreAI.swift`), and the host integration lives in `AnemllAgentHost/VoiceGemmaVisionCoreAI.swift`.

## Rebuilding

No separate build step or sibling repository is required:

```bash
xcodebuild -project AnemllAgentHost.xcodeproj -scheme AnemllAgentHost -configuration Release build
```

The corresponding Gemma 4 E2B + Vision `.aimodel` / weight packages are distributed separately via Hugging Face (`anemll/anemll-agent-coreai`), downloaded by the in-app Setup wizard, and compiled on-device by Apple Core AI on first launch.

## Resyncing from `anemll-forge-gemma-e2b`

These files originate from the ANEMLL Forge Gemma 4 E2B repository (MIT License, Copyright (c) 2026 ANEMLL contributors). If upstream changes are made there, resync with:

```bash
FORGE_ROOT="../anemll-forge-gemma-e2b"
cp "$FORGE_ROOT/research/qwen4/ios_qwen4_verify/GemmaE2B/gemma4_native.h" AnemllAgentHost/Gemma4Native/
cp "$FORGE_ROOT/research/qwen4/ios_qwen4_verify/GemmaE2B/gemma4_native.c" AnemllAgentHost/Gemma4Native/
cp "$FORGE_ROOT/research/qwen4/ios_qwen4_verify/GemmaE2B/vision.c"        AnemllAgentHost/Gemma4Native/
cp "$FORGE_ROOT/coreai/swift_bridge/CoreAIBridge.swift"                  AnemllAgentHost/Gemma4Native/
```

Then rebuild and verify with `CC_GEMMA=NO xcodebuild -project AnemllAgentHost.xcodeproj -scheme AnemllAgentHost -configuration Release clean build`.
