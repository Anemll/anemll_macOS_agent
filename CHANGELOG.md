# Changelog

All notable changes to AnemllAgentHost are documented here.

## 0.5.3 - 2026-12-27 (Build 75)

### Added & Improved

- **Flicker-Free Push-to-Command (`⌥Z`) Single Speech Bubble** — retains one persistent `ReplyBubble` across listening, live Whisper partials, release/processing, confirmation, and final reply with zero intermediate order-outs or nil views; reserves space for native red mic / spinning progress indicators and `×`; grows monotonically during listening (no shrink jitter on Whisper corrections) and expands upward cleanly around the bottom-center anchor; separates revision-guarded `ReplyLifetime` expiry from rendering; proven with AppKit ordering/layout tests in `CommandPanelChecks` and streaming lifecycle tests in `WhisperStreamingChecks`.
- **Qwen Website-vs-App Fallback Parity** — Qwen 35B now routes `"open <website/service>"` cleanly to `open_url` when no matching Mac app is installed (never stretching short site names like `"X"` into unrelated installed apps like `Xcode`).
- **Remote-Aware & Scoped Outdated Forge Guard** — only alerts when a pre-`0.2.6` Forge is actively running or is the resolved launch bundle, and stays hidden while connected to a Remote / Custom API planner.

## 0.5.2 - 2026-12-27 (Build 74)

### Added

- **Outdated ANEMLL Forge (< v0.2.6) Red Alert & One-Click Upgrade** — detects any running or installed pre-0.2.6 `AnemllForge` app (which lacks the fixed visual pyramid KV cache) and displays a high-visibility red warning banner with a one-click **Upgrade Forge to v0.2.6** button in both the menu bar popover and Setup Step 3.
- **M1 / Cold-Cache Core AI & Forge Compilation Fix** — eliminates 15–20 min Apple M1 `ANECompilerService` contention caused by unconditional background `Jeff` ANE compilation (`p256_2k` now uses GPU on Apple M1 with a 60s fallback guard and only warms when `--jeff-shadow` is enabled); serializes Core AI warm-up in priority order (`Whisper → Gemma 4 E2B → EmbeddingGemma 2`); parses Forge `/health` `"status":"loading"` cleanly; and displays live amber compiling spinners (`Compiling <model> cache…`) for both Core AI and ANEMLL Forge first-run cache compilation.
- **Single-Instance ANEMLL Forge Lifecycle** — **Open Forge** activates an existing GUI window or hands off cleanly from headless `-server` mode without ever spawning duplicate instances fighting over port `:8081` / RAM; live popover health polling (`Online` / `Disconnected`) and an inline warning banner when another app holds macOS Secure Input (blocking `⌥A` / `⌥Z`).
- **About Anemll Agent Host** window accessible from the top header, footer, and `Settings ▾`, with clickable links to `anemll.com`, `@anemll` on X, GitHub, Hugging Face models, full Apache 2.0 / "AS IS" liability disclaimer, and third-party model/dataset attributions.

- **Local Core AI Voice & Vision Desktop Agent** running in-process on Apple Silicon Neural Engine (macOS 27+): Whisper Small EN speech recognition, Gemma 4 E2B + Vision screen inspection & offline planning, EmbeddingGemma 2 semantic label matching, and Jeff v4 hierarchical control ranking.
- **Agentic Tool-Calling Loop (`VoiceAgentLoop`)** with 20+ structured desktop tools, visibility-first world model, episodic memory, multi-turn sheet/dialog continuation, and seamless fallback from local ANEMLL Forge (`Qwen 35B-A3B`) or custom OpenAI-compatible URL APIs to local Core AI Gemma 4 E2B.
- **Push-to-Command (`⌥Z`)** hold-and-release global shortcut with transparent floating status bubble, customizable toggle (`⌥A`) & push-to-command hotkeys, clickable non-activating **`Yes` / `No`** confirmation buttons, and automatic hands-free Yes/No listening after Push-to-Command.
- **Hands-Free Doom Scroll (`auto_scroll`)** with smooth 30 Hz pixel scrolling, live `"stop"` / `"faster"` / `"slower"` / `"scroll up"` voice & button controls, `Esc` and app-switch safety stop.
- **Movable Persistent Reply Bubbles** — drag anywhere on the bubble (including text) to place on any monitor/position, persisted across launches; double-click to reset.
- **Guided Setup & Model Installer + Direct Updates** — one-click Core AI Pack installer with SHA-256 verification, delta weight update detection, bundled `AnemllForgeMac 0.2.6` server controls, and in-app self-updater (`Check for Updates`).

### Security & Privacy

- OS-level `ScreenCaptureKit` exclusion (`SCContentFilter`) of password managers, vaults, 2FA authenticators, and macOS `SecurityAgent` across Vision, whole-screen OCR, and local HTTP/MCP display captures.
- Fail-closed pixel redaction (`SecretRedactor.maskSensitiveRects`) for password fields, API keys, JWTs, Luhn payment cards, and SSNs before Vision encoding.
- System-wide secure-input & `AXSecureTextField` / autofill popover guards blocking voice typing into password fields and skipping speculative AX scans on blocked apps.
- Confirmation gates for destructive/irreversible actions (`quit`, `delete`, `empty trash`, `send`/`pay`, etc.) and optional Guided Step-by-Step mode.

## 0.2.1 - 2026-07-16

### Added

- Added an **Install Skills** target picker for Droid, Pi, Claude, Codex, and Grok.
- Added native MCP configuration for all five clients and automatic `pi-mcp-adapter` installation when Pi is available.
- Added tests for every install path, config preservation, targeted TOML replacement, and malformed-config safety.

### Changed

- Moved Codex skill installation to the current shared `~/.agents/skills` location.
- Skill sync status now covers all detected agent clients.

### Security

- MCP configuration merges preserve unrelated user settings and refuse to overwrite malformed JSON.
- Generated MCP entries reference `ANEMLL_TOKEN` instead of persisting the live bearer token.

## 0.2.0 - 2026-07-16

### Added

- Semantic Accessibility tree inspection, element actions, and condition-based waits.
- Bounded multi-action batches, app activation, paste, hotkeys, and drag input.
- ScreenCaptureKit capture on macOS 14 and newer, with a macOS 13 fallback.
- Retina-, crop-, and resize-aware coordinate conversion and capture timing metrics.
- Swift 6 core tests, macOS CI, live smoke tests, and a no-image model benchmark.

### Changed

- Moved protected endpoints to bearer-header authentication only.
- Reworked HTTP parsing around strict header/body limits and malformed-request rejection.
- Made inline image responses skip disk output by default.
- Reduced cursor-overlay update frequency and disabled the overlay by default.
- Updated the bundled Codex and Claude skills for the v0.2.0 API and security model.

### Security

- Restricted the listener to IPv4 loopback.
- Replaced the static token with a random 256-bit token and constant-time comparison.
- Added exact localhost Origin validation and bounded text, image, tree, batch, and wait inputs.
- Removed query-string token authentication; the debug viewer transfers its token through a URL fragment.
