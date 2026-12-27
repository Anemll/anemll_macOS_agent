# ANEMLL Computer Control — Installer & Model Distribution Specification

**Applies to:** `AnemllAgentHost 0.5.2 (42)+` · macOS 27+ (Apple Silicon)

## 1. Core Design Principle: Thin ~12 MB App Installer + First-Run Model Manager

Never bundle 4.5–24 GB of model weights inside the `.dmg` or `.pkg`:
- macOS Gatekeeper / Apple Notarization (`xcrun notarytool`) is fast and reliable on a ~12 MB `.dmg`.
- App updates remain ~12 MB without re-downloading models.
- Downloads are resumable, SHA-256 verified per file (`CryptoKit.SHA256`), and staged atomically before moving into place.

## 2. Unified On-Disk Layout

All downloaded assets live under a single Application Support directory (resolved by [VoiceModelPaths.swift](../AnemllAgentHost/VoiceModelPaths.swift), with transparent fallback to dev paths `~/Models` and `~/.anemll-embeddings`):

```text
~/Library/Application Support/AnemllAgentHost/
└── Models/
    ├── WhisperSmallEN/          # ~462 MB  (Required · Core AI speech)
    │   ├── encode.aimodel/main.mlirb
    │   ├── decode.aimodel/main.mlirb
    │   ├── mel.bin
    │   └── vocabulary.json
    ├── ForgeE2B/                # ~2.6 GB  (Required · Core AI Gemma 4 E2B + Vision)
    │   ├── tokenizer.model
    │   ├── layers.npy
    │   ├── vision.g4
    │   ├── tree8.aimodel/main.mlirb
    │   └── drafter.aimodel/main.mlirb
    ├── EmbeddingGemma2/         # ~1.4 GB  (Required · Core AI semantic index & memory)
    │   └── ane/
    │       ├── host/tokenizer.model
    │       ├── host/embed_tokens.safetensors
    │       └── text_embeds_s320/text_embeds_s320.aimodel/main.mlirb
    ├── JeffV4/                  # ~1.46 GB (Optional · slim Core AI bundle, NO 1.6 GB model.safetensors)
    │   ├── tokenizer.json
    │   ├── decision_config.json
    │   ├── embed_tokens_fp16.npy
    │   └── coreai/manifest.json + *.aimodel
    ├── Qwen35BCompact/          # ~11.2 GB dl / ~11.5 GB RAM (Option B · 2.5-bit Bonsai, 32K ctx, M1–M6 24–32 GB)
    ├── Qwen35BBalanced/         # ~16.8 GB dl / ~17.5 GB RAM (Option B · 4-bit, 64K ctx, M2–M6 32–48 GB)
    └── Qwen35BMax/              # ~22.5 GB dl / ~24.5 GB RAM (Option B · 4–6-bit, 128K ctx, M1–M6 64 GB+ Max/Ultra)
        ├── anemll-forge         # executable (chmod 0755)
        └── config.json + weights
```

## 3. Guided 4-Step Onboarding & Apple Silicon Platform Matrix

On a fresh Mac (or via **Models & Setup…** / `--onboarding`), `ModelManagerWindow` walks users through:
1. **Permissions:** Live-polled Accessibility, Screen Recording, and Microphone grants.
2. **Core AI Pack:** One-click streaming download (`URLSessionDownloadDelegate`) + SHA-256 verification + hot-reload with zero restart.
3. **Qwen 35B Planner (Option A / Option B / Core AI Only):** `HardwareProfile.detect()` reads `machdep.cpu.brand_string` (`M1`–`M6` Base/Pro/Max/Ultra), RAM, and free disk space to recommend the lowest-swap tier:

| Target Mac Tier | Typical Hardware | Recommended Setup | Runtime RAM |
|---|---|---|---:|
| **Core AI Only** | 16 GB M1–M5 | Gemma 4 E2B Core AI only (offline) | **~3–4 GB** |
| **Option B · Compact 35B** | 24–32 GB M1–M6 (multitasking-safe) | Managed `Qwen35BCompact` (2.5-bit Bonsai, 32K ctx) + 10 min idle unload | **~11.5 GB** |
| **Option B · Balanced 35B** | 32–48 GB Pro / M5 | Managed `Qwen35BBalanced` (4-bit, 64K ctx) | **~17.5 GB** |
| **Option B · Max 35B** | 64–128 GB+ Max / Ultra / M6 | Managed `Qwen35BMax` (4–6-bit, 128K ctx) | **~24.5 GB** |
| **Option A · External Forge** | Multi-Mac LAN (e.g. M5 → M6) | Download link + local/LAN URL + live Test Connection | **0 GB local** |
| **Custom URL API** | Escape hatch | Keychain-backed OpenAI-compatible API | **0 GB local** |

4. **Ready & Quick Test:** Launch at Login (`SMAppService.mainApp`) + one-click **Open Command Panel** test.

## 4. Signed `models.json` Manifest Format

Host a versioned `models.json` on Hugging Face or Cloudflare R2 (loadable via **Models & Setup…** or `--models-manifest <url>`):

```json
{
  "schemaVersion": 1,
  "releaseTag": "0.5.2",
  "forgeDownloadURL": "https://github.com/Anemll/anemll-forge",
  "packages": [
    {
      "id": "whisper-small-en",
      "name": "Whisper Small EN (Core AI)",
      "summary": "Local speech recognition on Apple Neural Engine + GPU",
      "kind": "core_ai",
      "required": true,
      "minRAMGB": 16,
      "totalBytes": 484000000,
      "installSubpath": "WhisperSmallEN",
      "requiredFiles": ["encode.aimodel/main.mlirb", "decode.aimodel/main.mlirb", "mel.bin", "vocabulary.json"],
      "files": [
        {
          "relativePath": "encode.aimodel/main.mlirb",
          "url": "https://huggingface.co/anemll/.../encode.aimodel/main.mlirb",
          "sha256": "<64-hex-sha256>",
          "bytes": 240000000
        }
      ]
    }
  ]
}
```

## 5. Pre-Release Checklist

1. **Core AI `.aimodel` chip compatibility:** Test compiled `.aimodel/main.mlirb` bundles on M1/M2/M3/M4/M5/M6; if ANE compilation is chip-family specific, serve per-family `models-<chip>.json` manifests (selected by `hw.model` / `machdep.cpu.brand_string`).
2. **Upload & sign model files:** Compute SHA-256 for every file, publish to Hugging Face / R2, and set the production default manifest URL in `ModelManifest`.
3. **Developer ID signing & notarization:**
   ```sh
   scripts/build-dmg.sh --sign "Developer ID Application: <Name> (<TEAM>)" --notarize
   ```
4. **Auto-updates (optional):** Integrate Sparkle 2 with EdDSA signatures so app binary updates remain ~12 MB while preserving `~/Library/Application Support/AnemllAgentHost/Models/`.
