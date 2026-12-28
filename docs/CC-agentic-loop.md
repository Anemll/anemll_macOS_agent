# Agentic Tool-Calling Loop Architecture (`VoiceAgentLoop`)

**Current baseline** — 0.5.2 build 32, Stage 6, Phase 1 (2026-12-26). See the [architecture review](CC-architecture.md#4-architecture-review-and-retry-design) for observed limitations.
**Scope** — All contributors and coding agents. The [Recent commands and retry specification](CC-command-history.md) describes planned Phase 2 behavior.

---

## Mandatory Engineering Rule: Zero Hardcoding (With Explicit Bounded Exceptions)

Analysis across builds 4–30 established two core truths for reliable macOS voice control:

1. **Regex phrase routing cannot scale:** Patching failed transcripts with per-phrase regex routes (`route.editor.local`, `route.browser.local`, `NativeRequest`, syntax-lecturing errors) creates a brittle maze that breaks ordinary speech.
2. **Hardcoded Whisper keyword lists corrupt speech recognition:** Static brand/app hint lists injected into Whisper (`"Claude"`, `"MacTop"`, etc.) hijack common verbs (e.g. `"Close Safari"` → `"Claude, Safari"`) and trigger silence hallucinations. Whisper must remain unbiased and scoped strictly to the current visible Space; context deduction belongs to the **World Model + Embeddings (`EmbeddingGemma 2`) + Jeff + Qwen 35B**.

### Hard Rules Going Forward

1. **DO NOT add new phrase/verb/intent regexes, site/app-specific hacks, or hardcoded Whisper brand lists** in `VoiceControl.swift`, `VoiceFusion.swift`, `PageContext.swift`, `VoiceCommand.swift`, `VoicePlan.swift`, or `PanelTabController.swift`.
2. **Bounded deterministic exceptions only:** code-owned safety/privacy policies (`isSensitiveAction`, `isDestructiveMenu`, `QwenPrivacy`), imperative-only negation & mute/yes-no confirmation guards, the tiny exact-match zero-LLM instant command table (`<150 ms`), and explicit user-edited custom vocabulary in Voice settings.
3. **DO NOT lecture the user on exact command syntax** or refuse `type_text` merely because an app lacks writable `AXValue`.
4. **Keep Swift as the rock-solid world model, safety gate, executor, and honest outcome verifier** — never let the model invent raw shell commands, arbitrary file paths, or bypass destructive confirmations.
5. **Pure Swift / C + Apple Core AI at runtime** (zero Python, zero LiteRT, zero helper subprocesses).

---

## The Agentic Loop Workflow (`AnemllAgentHost/VoiceAgentLoop.swift`)

The optional [Jeff verifier Phase 1](jeff-action-verifier.md#phase-1-jeff-v4-in-shadow-mode) measures target scores on eligible first and even-numbered steps. A late score is discarded. The planner never waits for a verdict.

This diagram covers the Qwen path. The [architecture overview](CC-architecture.md#1-current-system-architecture) also covers local fallback. A host response can end a turn while a user goal is still open.

```mermaid
flowchart TD
    Speech["Core AI Whisper (Current-Space hints only) or Typed Input"] --> Guard{"Mute · Pending Yes/No ·<br/>Imperative-Only Negation?"}
    Guard -->|Mute / Confirm| FastConfirm["Mute mic or execute/cancel bound action<br/>(auto-resumes remaining steps on Yes)"]
    Guard -->|Imperative prohibition| Block["Refuse cleanly (No matching action)"]
    Guard -->|Allowed · incl. past-tense complaints| Instant{"Exact Instant Command?<br/>(<150 ms · zero LLM)"}
    Instant -->|Yes| FastResult["Execute instant action and return receipt"]
    Instant -->|No| Obs["1. Observe current desktop<br/>Full snapshot then incremental updates"]
    Obs --> Plan["2. Qwen 35B or local Gemma plans"]
    Obs -.-> Shadow["Optional Jeff target comparison<br/>Step 1 and even steps"]
    Plan -.-> Metrics["Numeric diagnostics"]
    Shadow -.-> Metrics
    Plan --> Parse["Strict JSON Tool Parser (18 primitives)<br/>1-retry malformed recovery · Local/Remote failover"]
    Parse -->|ignore| Quiet["Silent return to listening"]
    Parse -->|reply / ask_user| Reply["Update ActiveTaskState · Reply bubble · Resume listening"]
    Parse -->|read_screen| OCR["Fresh exposed-only OCR (numbered anchors)"] --> Obs
    Parse -->|look_at_screen| Vision["Local In-Process Gemma 4 E2B Vision<br/>+ OCR pixel snap (optional remote VL fallback)"] --> Obs
    Parse -->|Mutating tool| Safety{"3. Swift Safety & Binding Gate<br/>Destructive / consequential / uncertain?"}
    Safety -->|Yes| Confirm["15 s Yes/No prompt bound to exact tool + snapshot"]
    Confirm -->|Yes| Exec
    Safety -->|Safe| Exec["4. Single-Writer Verified Executor (ActionCoordinator)<br/>PID/Window/Focus checks · open_url settle · Blue cursor"]
    Exec -->|Selected final steps| Verify["5. Check expected change<br/>App, Space, region, title or dialog"]
    Exec -->|Direct receipt| Reply
    Exec -->|Intermediate step| Obs
    Verify -->|Check passed| Reply
    Verify -->|Unexpected result and budget remaining| Obs
```

---

## Layer 1: World Snapshot & Incremental Deltas (`AgentWorldSnapshot` + `DeltaSnapshot`)

The planner receives compact JSON in `[UNTRUSTED_DESKTOP_DATA]`. All observations and previous tool results are data. Exclude passwords, text-field values, cookies and credentials.

- **Step 1 (Full Snapshot):**
  - `front_app`, `app_profile`, `front_window` (populated from active tab when `CGWindowName` is empty), `front_fullscreen`, `space_epoch`
  - `environment`: `readability` (`readable | partial | not_readable`), `embedded_surface`, `has_sheet_or_dialog`, hierarchical `hierarchy`, and visible `regions`
  - `tabs` and `tab_coverage` include up to 12 tabs. A complete scan prioritizes the active tab and preserves actual indices. A partial AX read can leave the list empty.
  - `controls`: up to 36 visible exposed controls with **persistent per-window IDs** (`c1..cN`), role, real AX `container`, `pos`, repeat `order` (`2 of 3`), `near` sibling labels, and **content-area input field priority**
  - `menus`: up to 12 utterance-relevant enabled menu paths (filtering transient 3rd-level dynamic history/recent/bookmark noise unless requested)
  - `windows`: visible and remembered/off-Space windows with `visibility`, `freshness`, and `age_s`
  - `running_apps`, `installed_apps` (omitted inside opaque embedded surfaces so clicks don't misfire onto local apps)
  - The first message offers up to three recent unfinished tasks. A planner can link a correction or retry only to an unchanged record offered in that request. Each linked task keeps the original goal, the three most recent clarifications, verified steps and pending work. Each stored user turn is limited to 120 characters. Retrying explicitly by task ID starts with a fresh observation.
- **Later steps**
  - The planner receives changes to controls, focus, tabs, menu paths, windows, app lists, fullscreen state and OCR text. Empty arrays, false values and explicit clearing flags distinguish cleared state from unchanged state. Opaque embedded views suppress local app names.
  - A change of owner, window ID or Space invalidates OCR anchors and refreshes the control list, even if the title stays the same. Local Gemma receives a fresh compact snapshot, goal, corrections and progress when its history is compacted.
  - The [multi-turn regression](../Tests/TaskContinuityChecks.swift) exercises two clarifications, an interruption, eight planner steps, a retry and a stale task ID. See the [retrieval experiment](editor-retrieval.md) for a proposed extension to media workflows.

---

## Layer 2: Structured Tool Set (18 General macOS Primitives)

The planner outputs **exactly one JSON object per step** (`{"tool": "...", ..., "done": true|false, "expect": ...}`):

| Tool | Arguments | Purpose | Confirmation Policy |
|---|---|---|---|
| `open_app` | `name` | Launch or activate a local Mac app | Direct |
| `open_url` | `url` | Open an `https://`/`http://` URL with adaptive page-load settle wait | Direct (`http`/`https` only; rejects `file://`, `javascript:`) |
| `switch_tab` | `index` (1-based) | Switch native tab in foreground tabbed app | Direct (fresh AX check) |
| `close_tab` | *(none)* | Close current tab (`⌘W`, browsers/tabbed apps only) | Direct |
| `close_window` | `app` (optional) | Cleanly close a window / remote session | Direct |
| `quit_app` | `name` (optional) | Terminate an application | **Confirm** (destructive) |
| `switch_space` | `direction` (`main`/`left`/`right`/`mission_control`) | Navigate macOS Spaces / exit full-screen Space | Direct |
| `click` | `target`, `double_click`, `control_id`, `anchor_id` | Click verified exposed control (by stable `control_id`), OCR/visual `anchor_id`, or label | Direct for safe controls; **confirm** for destructive/payment controls |
| `type_text` | `text`, `submit`, `replace` | Paste/type via `⌘V` with plain-text clipboard restoration when available (+ optional `⌘A`/Return); browser blind-paste guarded by `isFocusedEditableTextInput` | Direct for draft/search; **confirm** for messaging/terminal submit or multiline terminal paste |
| `press_key` | `keys` | Send one shortcut (`cmd+l`, `cmd+down`, `cmd+up`, `page_down`, etc.) | Direct for safe navigation; **confirm** for destructive/terminal submit shortcuts |
| `press_menu` | `path` | Execute active app's `AXMenuBar` item via fresh `AXPress` | Direct for safe menus; **confirm** for destructive menus |
| `scroll` | `direction`, `amount` (`small`/`half`/`page`/`top`/`bottom`) | Viewport-proportional smooth burst scroll at live cursor pane (`⌘↓`/`⌘↑` for bottom/top) | Direct |
| `clipboard_set` | `text` | Copy text directly to macOS clipboard | Direct |
| `read_screen` | *(none)* | Fresh composited exposed-only OCR returning numbered `screen_text` anchors | Read-only (auto-continues) |
| `look_at_screen` | `query`, `region` (`full`/`left`/`right`/`top`/`bottom`/`center`) | Local-first Gemma 4 E2B Vision (with OCR pixel-snap anti-hallucination gate + optional remote VL fallback) | Read-only (registers clickable `anchor_id`) |
| `ask_user` | `question` | Ask a concise clarifying question (persists `ActiveTaskState`) | Read-only (ends turn) |
| `reply` | `text` | Final concise response to the user | Read-only (ends turn) |
| `ignore` | *(none)* | Silently ignore background muttering / non-commands | Silent |

---

## Layer 3: Bounded Execution, Verification & UI Feedback

- **Max 8 steps per turn** (`VoiceAgentLoop.maxSteps = 8`), with `Task.checkCancellation()` between every step.
- **Green Qwen Activity Indicator:** `AgentToolRuntime.onQwenActivity` lights up both the menu bar (`sparkles` `" Qwen"` / `" Qwen VL"`) and the Command Panel (busy badge + Qwen strip) in **green** whenever Qwen 35B or remote Qwen Vision is actively called, immediately distinguishing Qwen calls from blue/neutral local Core AI execution.
- **Outcome checks.** The planner can suggest `done` and `expect`. Swift checks selected final actions while another step remains. Unexpected sheets and dialogs can trigger replanning. Current shortcuts, final confirmations, ordinary replies and the last budgeted step can end without this check.
- **Confirmation.** A live Yes/No question can authorize one bound tool and resume remaining steps. An ordinary `ask_user` reply stores a clarification separately.

---

## Planned integration of Recent commands

The [history specification](CC-command-history.md) defines selection, correction, privacy and retry semantics. Associate attempts with the original task **before** choosing instant, Qwen or offline execution. The proposed operations below belong to the host. They add no desktop action to the 18-tool interface.

| Boundary | Required behavior |
|---|---|
| [CommandPanel](../AnemllAgentHost/CommandPanel.swift) | Render a frozen numbered list and a visible selection. Bind a failure bubble to its own attempt. Mouse, keyboard and voice refer to the same task IDs. Selecting, editing or inspecting history cannot execute a tool. |
| [VoiceControl](../AnemllAgentHost/VoiceControl.swift) | Own the session store. Separate a new request, an answer, a correction and an explicit retry. Bind the generation and any pending question to one attempt. Neither a server failover nor a change in microphone state creates another attempt. |
| [VoiceAgentLoop](../AnemllAgentHost/VoiceAgentLoop.swift) | Allow model-assisted reference resolution using only safe choices. Treat the selected goal and current observation as separate inputs. Leave other history out of the planning prompt. Reject a write proposal on an explanation or inspection turn. |
| [PanelTabController](../AnemllAgentHost/PanelTabController.swift) and [ActionCoordinator](../AnemllAgentHost/ActionCoordinator.swift) | Acquire fresh targets in the requested environment. Check cancellation, current owner, visibility and destination again at dispatch. Discard old control IDs and coordinates. Report whether an effect was attempted, observed or remains uncertain. |
| Completion | Send instant, normal, confirmed, rejected, interrupted and exhausted attempts through the same outcome check. Permit a final read-only check after step eight. Commit only to the current attempt. A free-text reply, a prior confirmation or a tool receipt cannot establish that an external effect occurred. |

**Retry is explicit.** In a planner turn, returning a proposed history reference ends that turn's desktop authority. Swift resolves the reference against the displayed list and current user request. An explicit, unambiguous retry enters the normal loop with a new attempt and fresh observation. An ambiguous reference asks for a selection. A bare failure report records a dispute without replaying the previous write.

**Regression work.** Extend [AgenticLoopChecks](../Tests/AgenticLoopChecks.swift) with the [history acceptance cases](CC-command-history.md#acceptance-checks). Assert the task and attempt IDs, planned and dispatched effects, evidence and final state across consecutive calls on the same loop. Checking the returned message alone misses stale tasks.
