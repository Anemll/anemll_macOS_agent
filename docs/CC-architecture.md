# ANEMLL Computer Control for macOS — Architecture & Workflow

**CC branch · 0.5.2 build 40 · Stage 6, Phase 3**

**[Gemma and Jeff workflow · Phase 2 routing replay](jeff-action-verifier.md#phase-2-routing-replay).** The offline experiment tests extracting intent and the requested name separately from ranking visible controls. The live [Phase 1 observer](jeff-action-verifier.md#phase-1-jeff-v4-in-shadow-mode) remains opt-in. It compares planner choices with Jeff’s scores and has no execution authority.

Build 33 shipped request identity (`t1`, `t2`, …), factual per-step `StepRecord` tracking, resume from last verified step, and the minimal 3-command **Recent** tray (`Retry` + `Why`). Build 34 added **in-process Core AI Gemma 4 E2B (`g4_stream`) automatic offline planner fallback**. Build 35 raised loop/vision budgets to **20 steps / 16 Vision calls** with dynamic post-action observation resets, LaunchServices browser-aware `open_url`, structural multi-clause compound continuation, `press_key` repeat counts, and safe non-terminal media seek keys. Build 36 integrated **hierarchical Jeff v4 (`macos-v4-e3-s0`)** directly on ANE (`~67 ms`). Build 37 added an optional Keychain-backed OpenAI-compatible URL API escape hatch. Build 38 added universal spatial/media tools (`set_slider`, `drag`, `click_at`), Chrome `switch_tab` fallback, and structural residual-goal continuation. Build 39 shipped the **EmbeddingGemma 2 shared semantic index** (`SemanticVectorCache` + Accelerate `vDSP_dotpr`), **speculative pre-observation while speaking** (`~28 ms`), and **local `SecretRedactor`** password-manager/secret pixel masking. Build 40 split `look_at_screen` into **`mode: "locate"` vs `mode: "describe"`** (un-gridded 2×-resolution local Gemma 4 E2B Vision, zero OCR snapping) and added iterative multi-frame video search, cutting live end-to-end YouTube video-scrub tasks from **40.9 s → 19.1 s** with **~97% Qwen KV prefix cache reuse**.

### Engineering constraints

- Follow [AGENTS.md](../AGENTS.md). Extend the general planner and tools. Keep deterministic safety, privacy, mute, pending Yes/No, imperative negation, small exact instant commands and user-configured vocabulary. Avoid new phrase routes, app exceptions and static Whisper brand hints.
- Use Swift and C at runtime. The four local inference paths below run in the macOS 27 host using Core AI. Qwen uses a separate Forge server and transport.
- Treat live, visible observations as current evidence. Remembered, covered and off-Space items guide discovery only. Reobserve before acting.

Related documents: [Agentic Tool-Calling Loop](CC-agentic-loop.md) · [Desktop World Model](CC-world-model.md) · [Development Log](CC-dev-log.md) · [Whisper on Core AI](../Whisper.md) · [Jeff Handoff](CC-jeff-handoff.md)

---

## 1. Current system architecture

The host owns observations, permissions and execution. Qwen 35B plans nontrivial requests and recovery when enabled. When Qwen is off, offline, or unavailable after failover, `VoiceAgentLoop` automatically falls back to **in-process Core AI Gemma 4 E2B (`g4_stream` on ANE)** using a compact snapshot and the same 21 JSON tools, safety gates, and outcome verification. A fresh observation can affect the next decision. Jeff currently measures candidate selection in shadow mode.

```mermaid
flowchart TD
    Speech["Speech"] --> Whisper["Whisper in process<br/>Current-Space hints"] --> Gate
    Whisper -.->|Partial speech| SpecObs["Speculative pre-observe<br/>Read-only AX + EmbeddingGemma 2"]
    SpecObs -.-> World
    Typed["Typed command"] --> Gate["VoiceControl<br/>Mute, pending answer, negation"]
    Gate --> Instant{"Exact instant action?"}
    Instant -->|Yes| Exec
    Instant -->|No| World["Window and Space state<br/>Fresh controls, tabs and menu paths"]
    AX["Accessibility events and window exposure"] --> World
    World --> Snapshot["Step 1 snapshot, then deltas<br/>EmbeddingGemma 2 semantic curation"]
    Snapshot --> Planner{"Qwen 35B available?"}
    Planner -->|Yes| Qwen["Qwen 35B planner<br/>Up to 20 steps (Green)"]
    Planner -->|No / Outage| Gemma["Gemma 4 E2B in-process ANE<br/>Up to 8 steps (Blue)"]
    Snapshot -.->|Step 1 and even steps| Jeff["Jeff v4 ANE shadow"]
    Jeff -.-> Metrics["Selection metrics"]
    Qwen -.-> Metrics
    Gemma -.-> Metrics
    Task["Per-request TaskRecords & StepRecords<br/>Retry + Why history"] <--> Qwen
    Task <--> Gemma
    Qwen -->|Read| Read["SecretRedactor → OCR or local Gemma Vision<br/>locate (grid+OCR) / describe (clean 2× res)"] --> Snapshot
    Gemma -->|Read| LocalRead["SecretRedactor → OCR or local Gemma Vision only"] --> Snapshot
    Qwen -->|Act| Policy["Swift policy and target checks"]
    Gemma -->|Act| Policy
    Policy -->|Confirmation needed| Confirm["Bound Yes / No"]
    Confirm -->|Yes| Exec
    Policy -->|Allowed| Exec["Tool executor and ActionCoordinator"]
    Exec -->|Selected final actions| Verify["Check expected effect"]
    Verify -->|Mismatch with budget left| World
    Exec -->|More steps| World
    Verify -->|Accepted| Result
    Exec -->|Direct receipt| Result
    Qwen -->|Reply or ask| Result["Panel response + Recent tray"]
    Gemma -->|Reply or ask| Result
    classDef local fill:#dcecfb,stroke:#346794,color:#102c48
    classDef qwen fill:#d7f3df,stroke:#1f7a3f,color:#0d3d1f
    classDef guard fill:#fdf0ce,stroke:#936526,color:#502d08
    class Whisper,SpecObs,World,Snapshot,Task,Gemma,Jeff,Read,LocalRead local
    class Qwen qwen
    class Gate,Instant,Planner,Policy,Confirm,Verify guard
```

## 2. Turn workflow and user feedback

1. [VoiceControl](../AnemllAgentHost/VoiceControl.swift) admits a final spoken or typed turn. It owns the microphone session, cancellation generation, live confirmations, and planner availability. When Qwen is unavailable it can switch servers or enter the local routes.
2. [VoiceAgentLoop](../AnemllAgentHost/VoiceAgentLoop.swift) handles instant actions or asks for a world snapshot. The planner requests observations, proposes one tool at a time, asks for clarification or replies. [The tool specification](CC-agentic-loop.md) defines the 21 desktop and dialogue primitives.
3. [PanelTabController](../AnemllAgentHost/PanelTabController.swift) assembles observations and dispatches operations. The loop selectively checks expected effects. The panel can display a reply, a question or a tool receipt. A completed UI turn alone says nothing about the outcome of a multi-step task.

### Visual Status Language (Menu Bar & Floating Command Panel)

| UI State | Menu Bar | Command Panel | Meaning |
|---|---|---|---|
| **Listening** | Red mic (`Listening`) | Green active mic + cyan audio meter | Capturing local speech via Core AI Whisper |
| **Muted / Idle** | Robot icon (green when server running) | Red crossed-out mic (`mic.slash.fill`) | Ready for Option-A / click / typed command |
| **Local Fast Path / Core AI** | Blue waveform (`Voice` / `Gemma`) | Neutral/blue spinner | Zero-LLM instant command or local Core AI execution |
| **Qwen Active** | **Green sparkles (`Qwen` / `Qwen VL`)** | **Green dot, green badge, green border glow** | Qwen 35B planner or remote Qwen Vision in flight |

---

## 3. What Build 40 implements

Build 33 implemented request identity (`t1`, `t2`, …), factual per-step `StepRecord` tracking, verified-step resume, and the 3-command Recent tray (`Retry` + `Why`). Build 34 unified online and offline execution inside `VoiceAgentLoop` with automatic in-process Core AI Gemma 4 E2B (`g4_stream`) fallback whenever Qwen 35B is off or unreachable. Builds 35–40 expanded the loop to 21 tools, 20 steps / 16 Vision calls, hierarchical Jeff v4 ANE, EmbeddingGemma 2 semantic curation + speculative pre-observation, local `SecretRedactor` pixel masking, and dual-mode Vision (`locate` vs `describe`). See the [development log](CC-dev-log.md).

### Models

| Component | Current role |
|---|---|
| [Whisper](../AnemllAgentHost/VoiceWhisperCoreAI.swift) | Local ANE encoder and GPU decoder with batched prefill. [Speech hints](../AnemllAgentHost/VoiceFusion.swift) use current-Space context and user vocabulary. Triggers read-only speculative pre-observation on partial speech (`~28 ms`). |
| [EmbeddingGemma 2](../AnemllAgentHost/VoiceLabelsCoreAI.swift) | Shared `InProcessLabels.shared` singleton + persistent 2,048-entry `SemanticVectorCache` + Accelerate `vDSP_dotpr`. Curates controls, menus, installed apps (`>= 0.78`), and hybrid Jeff v4 shortlists in `~23–33 ms` on ANE. |
| [Jeff](../AnemllAgentHost/VoiceJeffCoreAI.swift) | With `--jeff-shadow`, observes eligible first and even-numbered steps. Up to five ranked controls go to **v4 (`macos-v4-e3-s0`)** using hierarchical `jeffDescription` and `env` (`--jeff-v3` pins flat v3). Records the proposed ID’s score, best alternative and abstention score when available. A busy, stale or late comparison is skipped. |
| [Gemma 4 E2B (Vision + Offline Planner)](../AnemllAgentHost/VoiceGemmaVisionCoreAI.swift) | Dual-mode local Vision on ANE: **`locate`** (140 visual tokens, cyan coordinate grid, OCR point-snapping) and **`describe`** (280 visual tokens, clean un-gridded pixels, zero OCR snapping, ~2.1–2.4 s), **plus** automatic offline JSON tool planner (`planJSON` via `g4_stream` on ANE, 0 MB extra RAM, ~320–490 ms/step) when Qwen is off or unavailable. Never calls remote Qwen Vision in offline mode. |
| [Qwen 35B](../AnemllAgentHost/VoiceQwenAdvisor.swift) | Primary 20-step planner and recovery via local ANEMLL Forge (`127.0.0.1:8081`) or optional remote/custom OpenAI-compatible URL API. Green identifies in-flight planner or remote Vision calls. |

### 3.1 Universal Media Scrubbing & Dual-Mode Local Vision

Scrubbing inside embedded web video players (YouTube, Vimeo, Loom) and native macOS players (QuickTime, VLC) works under general agentic control with **zero app- or site-specific hardcoding**, enabled by six architectural mechanisms:

1. **Safe non-terminal media seek keys ([VoiceAgentLoop.swift](../AnemllAgentHost/VoiceAgentLoop.swift#L692-L725)):** Single-key media controls (`0`–`9`, `j`/`k`/`l`, `,`/`.`, `f`/`m`) bypass confirmation friction when the focused window is neither a terminal/shell nor an editable text field, and `press_key` accepts `count` (`1...10`) so the planner can jump to 50% (`["5"]`) or step +10 s (`["right"], count: 2`) in a single turn.
2. **Universal spatial & slider primitives ([VoiceAgentLoop.swift](../AnemllAgentHost/VoiceAgentLoop.swift#L574), [PanelTabController.swift](../AnemllAgentHost/PanelTabController.swift)):** `set_slider` (alias `scrub_media`) writes directly to exposed macOS `AXSlider` controls or clicks their horizontal track at `percent%`, while `drag` and `click_at` handle custom canvas/web scrubbers when no `AXSlider` is exposed.
3. **Expanded multi-step & Vision budgets ([VoiceAgentLoop.swift](../AnemllAgentHost/VoiceAgentLoop.swift#L929)):** `maxSteps = 20` and `maxVisionCalls = 16`, resetting `consecutiveVisionWithoutAction` after every real action so seek→inspect loops can iterate across many timestamps.
4. **Structural compound-goal continuation:** `substantiveClauseCount` and `openAppHasResidualGoal` prevent opening a browser or loading a search page from prematurely ending a multi-clause instruction (*"open chrome, search …, scrub …, and find …"*).
5. **Dual-mode Vision — `locate` vs `describe` ([VoiceGemmaVisionCoreAI.swift](../AnemllAgentHost/VoiceGemmaVisionCoreAI.swift#L32), [VoiceAgentLoop.swift](../AnemllAgentHost/VoiceAgentLoop.swift#L624-L645)):**
   - `mode: "locate"` (default for clicking/targeting) draws a cyan coordinate grid (`140` tokens) and verifies coordinates via OCR snapping.
   - `mode: "describe"` (auto-inferred for scene/video-frame inspection) sends the un-gridded `cleanJpegData` at **2× visual token resolution** (`280` tokens), ignores browser toolbars/search bars, and bypasses OCR snapping so Vision inspects the actual video frame instead of latching onto page text.
6. **Local ANE Vision preserves Qwen's KV prefix cache:** Remote `qwen-vl` fallback previously evicted Qwen 35B's KV cache (`cached_tok=0`, adding ~5 s per step). Running `mode: "describe"` locally on in-process Gemma 4 E2B keeps **~97% of Qwen's KV prefix cached** across every seek→inspect step (`667 ms–1.0 s` per Qwen decision).

**Live Build 40 verification (`turn=20B4B294`, M6 Qwen 35B + local M5 ANE Gemma 4 E2B):**

| Metric | Build 39 | Build 40 |
|---|---:|---:|
| End-to-end runtime (`open chrome, search …, scrub to 50%, find frame`) | 40.9 s | **19.1 s** |
| Remote `qwen-vl` fallbacks (cache evictions) | 1 (`cached_tok=0`) | **0** |
| Qwen KV prefix cache hit rate on Steps 2–8 | Broken on Step 5 | **~97% every step** (`667 ms` on Step 7) |
| Search-bar false OCR snap during frame inspection | Yes (stopped loop) | **0** (`mode=describe`, `snapped=0`) |
| Iterative multi-frame seeking | Gave up after 1 frame | **Sought forward (`right ×2`) & re-inspected** |

### Observation and execution

- [DesktopWorldStore](../AnemllAgentHost/VoiceWorldModel.swift) tracks visible and remembered windows, displays, Space changes and AX invalidations. The planner sees a compact app/window hierarchy and region counts. A region's presence does not establish keyboard focus.
- The snapshot prioritizes input roles among 36 controls. Each per-window ID uses container, role, normalized label and occurrence. Reordering identical rows or navigating in place can change what an ID refers to. Resolve the intended control again before dispatch.
- For a complete AX tab scan with more than 12 entries, the host prioritizes the active tab, query matches and neighbors with their original indices, reporting partial coverage. A partial AX read can omit the list. Menu selection filters transient deep entries.
- The first snapshot contains full selected context. Later steps can omit unchanged controls. Window transitions clear vision anchors and inspection flags. Within a window, view changes can leave the OCR read budget exhausted. Delta semantics and cache reuse require separate measurement.
- The loop holds one five-minute `ActiveTaskState` and includes up to six recent turn summaries. An `ask_user` clarification and an executor-bound confirmation are separate mechanisms. A confirmed intermediate action can resume the remaining steps.
- Browser paste checks focused editability. URL navigation polls for a loaded surface. Scrolling uses viewport-sized bursts and can still move the physical pointer to the window center. Clipboard restoration currently saves only a string.

## 4. Architecture review and retry design

**The largest gap is identifying which user goal a result belongs to and what actually succeeded.** A single active task and a short conversation buffer cannot reliably represent several unfinished requests. Keep the world model responsible for current observations and add a session history responsible for request identity and past outcomes.

### What the review reproduced

On the Build 32 source, isolated Swift checks ran the planner loop with scripted tool responses, synthetic windows and a recording executor. These results establish host behavior under the supplied inputs. They do not measure live model accuracy or real UI success.

| Probe | Current behavior | Required change |
|---|---|---|
| Ask for a diagram, receive a clarification, then ask how many apps are running | The unrelated answer completes the diagram goal. A successful final click can also leave its task active. | Resolve new, follow-up and retry turns against distinct request IDs. End every attempt through one state transition. |
| Open a site and search. Force the planner to mark navigation done, then reply that the search finished | The host returns after opening. A later reply can mark the task complete without evidence of search. | Track required effects separately from tool returns. Verify the final result in the requested surface. |
| Ask where a control is, then supply a click from the planner | The proposed click reaches the mock executor. | Give questions and **Why?** a read-only capability boundary. |
| Report a visible sidebar without moving focus, or change only a revision after a double-click | Both can satisfy current checks. Verification also skips the last budgeted step. | Bind focus to the actual element and verify the expected effect even on step eight and after confirmation. |
| Read, change content inside the same window, then read again | Only one OCR request runs. Changing window IDs resets the budget. | Key observations by window, surface and content revision. Invalidate after scrolling, navigation, focus or layout changes. |
| Remove all tabs, change coverage and exit full screen | The delta omits the cleared list, coverage change and explicit false value. | Encode clears, coverage, base revision and next revision. Send a full snapshot when the baseline changes or cannot be reconstructed. |

The probes also rejected the wrong foreground app in the Screen Sharing example and a PID-only Space change, caught a new dialog, and distinguished duplicate Search IDs in Jeff telemetry. Preserve these checks.

### Shared contracts

The [Recent commands specification](CC-command-history.md) defines the user interaction, record lifetimes, voice selection, privacy and acceptance tests. This is planned work. The host should maintain four distinct records.

| Record | Owner | Lifetime |
|---|---|---|
| Request | Session history | One original goal across corrections and retries |
| Revision | User-approved edit | One version of the wording, scope and success criteria |
| Attempt | VoiceControl and planner | One try, including any bound clarification or confirmation |
| Step | Executor and verifier | One proposed operation and its observed effect |

```mermaid
flowchart LR
    UI["Recent commands"] -->|Select, Why? or Edit| History["Local session history"]
    History -->|Safe summary| UI
    UI -->|Explicit retry| Attempt["New attempt for selected revision"]
    Attempt --> Live["Fresh world observation"]
    Live --> Reconcile{"What remains?"}
    Reconcile -->|Satisfied| History
    Reconcile -->|Uncertain prior effect| Review["Check evidence or ask"] --> History
    Reconcile -->|Unfinished| Plan["Qwen plans remaining steps"]
    Plan --> Gate["Swift policy, binding and executor"]
    Gate --> Proof["Verify effect in scope"]
    Proof --> History
    Proof -->|More work| Live
```

### Proposed build order

1. Record typed outcomes from all paths, including instant, offline, confirmation, cancellation and timeout. Test task switching and final-step verification before enabling a retry button.
2. Add Recent, selection, **Why?** and **Edit** as local panel operations. Connect Retry to a fresh attempt with one active writer. Run the [acceptance checks](CC-command-history.md#acceptance-checks) with simulated writes first.
3. Repair delta clearing, observation invalidation and the distinction between visible and focused controls. Benchmark request size, time to first action and verified completion on matched tasks with and without history.
4. Extend [Jeff v4 shadow replay](jeff-action-verifier.md#phase-1-jeff-v4-in-shadow-mode) to larger annotated scenes and goal completion. `shortlist_hit` only tells whether a planner pick was available to Jeff. Agreement offers no authority to act.

## 5. Open engineering risks

- **Data boundaries.** [Local server selection](../AnemllAgentHost/ContentView.swift) stays on loopback unless a remote server or custom URL API is explicitly configured. Enforce allowed destinations separately for text and images, and keep screen-derived content out of verbose logs. The history feature must work without transcript logging.
- **Input isolation.** Recheck focus after waits and before paste or Return. Preserve clipboard formats and intervening changes. Remove the physical pointer move from pane scrolling.
- **Speed.** Benchmark planner prefix reuse before and after remote Vision calls with isolated and shared Forge sessions. A smaller delta alone cannot guarantee prefix reuse. Keep history selection and diagnosis off the inference path.
