# AGENTS.md — Repository Engineering Rules (Codex / Claude Code / Antigravity)

> **CRITICAL ARCHITECTURAL MANDATE (2026-12-26):**
> **STOP adding regex-based voice/phrase routes.** The voice host is moving to an **Agentic Tool-Calling Loop** ([docs/CC-agentic-loop.md](docs/CC-agentic-loop.md)).

## Hard Rules for All Coding Agents

1. **Zero hardcoding — no new regex routers, site hacks, or static Whisper brand lists (with bounded exceptions).**
   - Do **NOT** add new phrase regexes, verb allowlists, website/app-specific special cases, hardcoded Whisper prompt lists (`"Claude"`, `"MacTop"`, etc.), or syntax-lecturing error messages (`"Say 'type' followed by..."`) to `VoiceControl.swift`, `VoiceFusion.swift`, `PageContext.swift`, `VoiceCommand.swift`, `VoicePlan.swift`, or `PanelTabController.swift`.
   - Deduce intent and targets dynamically from the **Visibility-First World Model + Embeddings (`EmbeddingGemma 2`) + Jeff + Qwen 35B** (`AnemllAgentHost/VoiceAgentLoop.swift`), and keep Whisper hints strictly scoped to the current visible Space.
   - **Explicit bounded exceptions:**
     - Deterministic safety/privacy policies (`isSensitiveAction`, `isDestructiveMenu`, `QwenPrivacy`),
     - Pre-loop imperative-only negation (`isImperativeNegation`), mute, and yes/no/stop confirmation guards,
     - The tiny exact-match zero-LLM instant command table (`scroll`, `swipe left/right`, `main desktop`, `next/prev tab`, `back/forward`, `reload`, `zoom`, exact `open <app>`),
     - Explicit user-configured custom vocabulary in Voice settings for rare non-dictionary acronyms.
2. **Pure Swift / C at runtime.**
   - Zero Python in any shipping runtime path inside `AnemllAgentHost`. Python is allowed only for offline model export and test harnesses.
3. **Real macOS input for real apps.**
   - Never refuse `type_text` just because an editor (Rex, Terminal, Electron, ChatGPT, web inputs) does not expose writable `AXValue`. Use clipboard-preserving `⌘V` / `ScreenAndInput` when the target window is focused and verified.
4. **Visibility-first world model & safety invariants.**
   - Remembered/off-Space/covered state is for discovery only (`"Last I saw"`), never direct action authority.
   - Never log passwords, field values, tokens, or raw screen text in `CCTrace`.
   - Always confirm destructive/irreversible actions (`delete`, `quit`, `close other tabs`, `empty trash`, `reset`, `send`/`pay`) with a 1-word Yes/No prompt bound to the real executor.
5. **Log all architectural and behavioral changes** in [docs/CC-dev-log.md](docs/CC-dev-log.md).
6. **Follow local maintainer rules when present:** If `AGENTS.local.md` exists in the repository root (gitignored), read and follow its deployment and release-gating rules before publishing builds.

## Computer-control quality checks

For desktop QC, follow [SkyBench QC](docs/skybench-qc.md) alongside `Tests/run-cc-checks.sh`. Run live trials only in the dedicated test session. Report skipped trials separately and keep all results private unless publication is explicitly requested.

See [docs/CC-agentic-loop.md](docs/CC-agentic-loop.md), [docs/CC-architecture.md](docs/CC-architecture.md), and [CLAUDE_INSTRUCTIONS.md](CLAUDE_INSTRUCTIONS.md).
