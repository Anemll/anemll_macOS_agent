# Persistent Desktop World Model & Mismatch-Driven Recovery

[Architecture](CC-architecture.md) · [Agentic Loop](CC-agentic-loop.md) · [Command History](CC-command-history.md)

**Written 2026-12-25 for the CC branch (Milestone 3+ design, building on Milestone 1 `VoiceDesktopDirectory.swift` and Milestone 2 3-state AX & 96-label rank-before-cut).**

## Why a mental model is needed

Single-shot desktop agents fail on ordinary requests because they start every turn with amnesia:

1. They inspect only one shallow slice of the frontmost window (`AX` or a single screenshot).
2. They have no memory of windows on other macOS Spaces, other displays, or apps the user was just using.
3. When a target is absent from that first shallow read—or when an action does not produce the expected effect—they fold *unknown* into *non-existent* and immediately give up (`"No matching action"`).

A reliable local macOS agent should maintain a **persistent, event-updated, self-healing mental model of macOS state (`DesktopWorldModel`)** in pure Swift, reason over that structured model, and treat every miss or unexpected outcome as a **model-vs-reality mismatch** to diagnose and rebuild before giving up.

---

## First principle: model what the user sees

The mental model describes the desktop **as the person sitting at the screen perceives it**, not as raw system trees list it.

1. **Visibility comes first.** Every window and control is classified by user-perceived visibility: **fully visible**, **partly covered**, **covered** (behind another window on the same Space), **scrolled out of view**, **in a closed menu / unselected tab**, **minimized**, or **on another Space**.
2. **Words resolve against what is visible first.** References like *"that button"*, *"the other one"*, or *"what's on my main display"* match what the user can see now (and only fall back to remembered items with explicit `"Last I saw"` qualification). Controls completely covered by another window are excluded from visible matching.
3. **Never trust unseen state — keep the memory, drop certainty.** The moment a window stops being visible (covered by another window, minimized, or moved to another Space), it drops from **Live** to **Remembered**. Reading a hidden window through Accessibility is peeking (lower trust, never treated as what the user sees, never a basis for acting).
4. **Refresh in view before acting.** To act on a covered, minimized, or off-Space window—or state its current contents as fact—bring it into view first, read what is actually drawn, and then act.
5. **Pixels are the ground truth when AX is silent or stale.**

Every remembered window, tab list, and control set carries one of three explicit states:

| State | Meaning | May answer a question | May act |
|---|---|---|---|
| **Live** | Visible to the user (`fullyVisible` or `partlyCovered`), read just now, and watched for changes | Yes | Yes (after the usual fresh check at execution) |
| **Remembered** | Seen earlier; covered by another window, minimized, or on another Space since | Yes — explicitly qualified as **“Last I saw”** | No — bring into view and refresh first |
| **Unknown** | Never read, or the read failed, or just invalidated after an action | No — explicitly say unknown | No |

## Design principles borrowed from macOS window managers & GUI agents

- **Continuous live macOS window/workspace modeling:** Track apps, displays, windows, and Spaces via public `NSWorkspace`, `AXObserver`, and `CGWindowList` APIs.
- **Notification-calm settle checks & fingerprint diffs:** Wait for UI updates to settle after acting and compare observations to detect no-op or contradicted outcomes.
- **Revision-stamped observations & invalidation:** Stamp observations, invalidate a window's cache whenever the agent acts, pre-read while the user speaks, and bind clicks through short-lived references in front of stable IDs.

---

## macOS multi-Space and multi-display mechanics (public APIs only)

Two documented macOS behaviors explain why naive AX agents break across Spaces:

1. `CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)` returns **only windows visible on the current Space** (in front-to-back z-order).
2. `AXUIElementCopyAttributeValue(app, kAXWindowsAttribute)` frequently returns **`[]` (empty)** for windows residing on **other Spaces** or minimized.
3. However, `CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)` **does** include standard windows (`kCGWindowLayer == 0`, `kCGWindowAlpha > 0`) on **other Spaces and minimized**, with `PID`, `CGWindowID`, `bounds`, and `title` (when Screen Recording is available).

**Public-API reconciliation strategy (App Store / SIP safe — no private SkyLight or CGS calls):**

- **Dual `CGWindowList` diff (target `< 3 ms`):** Query both `.optionOnScreenOnly` and `.optionAll`.
  - Windows in `onScreen` → `placement = .currentSpace(zOrder: i)`.
  - Windows in `all − onScreen` (filtered to regular running apps, `layer == 0`, non-trivial bounds `w >= 64 && h >= 48`) → `.minimized` when `AXMinimized == true` is reported, otherwise `.otherSpace`.
- **No fabricated Space numbers:** Public macOS APIs notify *that* the Space changed (`activeSpaceDidChangeNotification`), never a numbered Space ID. Report `"current Space"`, `"another Space"`, or `"minimized"` rather than `"Space #4"`.
- **Space & focus lifecycle observers:** Subscribe to `NSWorkspace.shared.notificationCenter` for:
  - `activeSpaceDidChangeNotification` → increment internal `spaceEpoch`, demote windows from the departing Space from `.live` to `.remembered` while **retaining** their last-observed tabs/titles/structure, and lazily refresh the newly active front window.
  - `didActivateApplicationNotification`, `didLaunchApplicationNotification`, `didTerminateApplicationNotification`, `didHideApplicationNotification`, `didUnhideApplicationNotification` → update `AppNode` immediately and drop terminated apps.
- **Multi-display mapping:** Intersect each window's `bounds` with `NSScreen.screens` frames to tag every `WindowNode` with a `displayID` and human-readable display position (`main`, `left`, `right`, `above`, `below`).
- **Activating an off-Space or minimized window:** `NSRunningApplication.activate()` / `NSWorkspace.openApplication` raises the app (switching Spaces when the user's macOS Mission Control setting allows it), and is always treated as a visible action that the host announces clearly.

---

## Data model · `DesktopWorldModel`

All state lives in memory inside `AnemllAgentHost` (pure Swift, `Sendable` value snapshots, zero stored `AXUIElement` handles, zero raw screenshots, zero field values, zero passwords or terminal output).

```swift
struct DesktopWorldModel: Sendable {
    var revision: UInt64
    var currentSpaceEpoch: UInt64
    var displays: [DisplayNode]          // CGDirectDisplayID, frame, isMain, positionLabel
    var installedApps: [AppEntry]        // Cached 30 s, exact + deterministic aliases
    var apps: [pid_t: AppNode]           // All regular running apps
    var terminalTools: [String]          // Foreground tty process names (p_comm only)
    var memory: WorkingMemory            // 2-minute TTL references & mismatch history
}

struct AppNode: Sendable {
    let pid: pid_t
    let name: String
    let bundleID: String?
    var profile: AppProfile              // .browser | .sidebar | .terminal | .electron | .native
    var isFrontmost: Bool
    var isHidden: Bool
    var menus: [MenuEntry]               // Closed AXMenuBar (non-Apple, cached per app)
    var menuCoverage: MenuCoverage       // .complete | .partial(reason) | .unavailable(reason)
    var windows: [CGWindowID: WindowNode]
}

struct WindowNode: Sendable {
    let id: CGWindowID
    let pid: pid_t
    var title: String
    var bounds: CGRect
    var displayID: CGDirectDisplayID?
    var placement: WindowPlacement       // .currentSpace(zOrder: Int) | .minimized | .otherSpace
    var visibility: WindowVisibility     // .fullyVisible | .partlyCovered | .covered | .minimized | .otherSpace
    var exposedFraction: Double          // Exact exposed fraction in [0, 1] after z-order occlusion
    var freshness: Freshness             // .live | .remembered | .unknown
    var observationRevision: UInt64
    var lastSeenEpoch: UInt64
    var observedAt: ContinuousClock.Instant

    // Lazily populated structural sub-models (retained across Space switches / occlusion with staleness flags):
    var tabs: TabSummary?                // Ordered titles, selected index, partial flag
    var controls: ControlSummary?        // Widened labels + roles + ScanReasons
    var ocrAnchors: [OCRAnchor]?         // Populated ONLY on mismatch / sparse AX (ephemeral)
}

struct WorkingMemory: Sendable {
    var userFocusWindow: WindowKey?
    var agentTargetWindow: WindowKey?
    var lastMentioned: [EntityRef]       // Apps, windows, tabs, controls discussed in last 2 min
    var recentMismatches: [MismatchRecord]
}
```

### Privacy and lifetime rules

- **Never persist to disk** (in-memory only; cleared on quit, lock, permission loss, or user switch).
- **Never store** `AXUIElement` pointers across turns, raw images, text-field `AXValue` contents, secure fields, or terminal output.
- **Stale memory is for discovery only, never authority.** Finding a target in a retained off-Space or cached `WindowNode` tells the agent *where to look* or *what to explain*; any action still requires fresh live AX verification in the single-writer executor.

---

## The Expect → Observe → Diff → Diagnose → Rebuild loop

Instead of treating a first miss as `"No matching action"`, every turn treats the world model as a **hypothesis** checked against live macOS reality:

```mermaid
flowchart TD
    Req["User request (Whisper final / typed / Pi / MCP)"] --> Hyp["1. Reason over DesktopWorldModel<br/>Compact ~200-token mental-model summary<br/>Form expectation (target surface + predicted state)"]
    Hyp --> Obs["2. Targeted cheap observation<br/>CGWindowList / focused AX / AXMenuBar"]
    Obs --> Diff{"3. Diff expectation vs reality"}
    Diff -->|Match · read-only| Answer["Answer directly from verified state"]
    Diff -->|Match · action| Exec["Verified single-writer executor"]
    Exec --> Post["Post-action observation (Receipt)"]
    Post --> PostDiff{"Expected effect verified?"}
    PostDiff -->|Yes| Update["Patch DesktopWorldModel + increment revision"]
    PostDiff -->|No · mismatch| Diag
    Diff -->|Miss / drift| Diag["4. Diagnose mismatch<br/>• Window off-Space / minimized?<br/>• AX partial / Electron / canvas?<br/>• Target in another app/window?<br/>• Modal/sheet intercepted action?"]
    Diag -->|Budget remaining ≤3 read repairs| Rebuild["5. Targeted sub-graph rebuild<br/>• Diff .optionAll vs .optionOnScreenOnly<br/>• Search AXMenuBar & other WindowNodes<br/>• On-demand single Window OCR frame<br/>• Re-scan changed subtree"]
    Rebuild --> Hyp
    Diag -->|Budget exhausted| Explain["Report exact surfaces checked & concrete blocker<br/>(never bare 'No matching action')"]
    classDef local fill:#dcecfb,stroke:#346794,color:#102c48
    classDef guard fill:#fdf0ce,stroke:#936526,color:#502d08
    classDef safe fill:#d9f2e6,stroke:#2a7652,color:#123f30
    class Req,Hyp,Obs,Diag,Rebuild,Update local
    class Diff,Exec,Post,PostDiff guard
    class Answer,Explain safe
```

### Concrete mismatch diagnoses and automatic rebuild rules

| Mismatch observed | Diagnosis | Targeted rebuild action | Hard cap |
|---|---|---|---|
| Expected window absent from `.optionOnScreenOnly` | Check `.optionAll` diff | If found off-screen, mark `WindowNode.placement = .otherSpaceOrMinimized`. Tell user it is on another Space / minimized, or offer to bring the app forward. | 1 check (`< 3 ms`) |
| Target missing from front window's AX controls | Check `ScanReason` (`node_budget`, `time_budget`, `ax_read_failed`) + `AppProfile` | 1. Search active app's `AXMenuBar` (keyword + EmbeddingGemma semantic match).<br>2. Search other `WindowNode`s on current Space, then off-Space memory.<br>3. If front app is `.electron` or AX is partial/empty, run **one** in-memory window OCR frame (`ScreenCaptureBackend`) and attach `ocrAnchors` to that `WindowNode`. | ≤ 3 read-only hops (`<= 300 ms` total) |
| User mentions a tab/window belonging to a background app | Scope mismatch (user is in Terminal, target is in Safari) | Look up `AppNode`/`WindowNode` across all running apps (current Space first, then off-Space) instead of failing on the front window. | Included in Hop 3 |
| Action fired (`AXPress`) but `Receipt` shows state unchanged | Action had no effect, modal appeared, or wrong action type | Re-read that single `WindowNode` once to inspect new sheets/dialogs/focus and detect whether `AXOpen` or a menu command is required; propose at most **one** repaired step (never auto-loop clicks). | ≤ 1 post-action re-plan |
| `activeSpaceDidChangeNotification` or focus change mid-turn | World moved underneath in-flight turn | Increment `currentSpaceEpoch`, invalidate pending writes, preserve read-only snapshot under old epoch, and re-bind before any effect. | Always enforced |

---

## Compact mental-model serialization for local models

When Gemma 4 E2B, Jeff, or local Qwen 35B needs to interpret an ambiguous request or plan a recovery step, the host renders a bounded, deterministic text summary (~150–300 tokens) from `DesktopWorldModel`—never raw AX dumps:

```text
Displays: main (1728x1117), right (2560x1440)
Front [live]: Terminal (main) · "zsh — mactop" · tty: mactop · menus: 94 enabled
Current Space windows:
  - Safari [live, right]: "Forge Research — Safari" (tabs: 5, active: "Forge Research")
  - Preview [live, right]: "Q3 Pricing Report.pdf"
Other Space / minimized [remembered]:
  - Mail (another Space): "Inbox (2 unread)"
  - Visual Studio Code (minimized): "macOS_agent"
Recent refs: Safari "Forge Research" tab
```

With this 10-line mental model:
- *“Where is Mail?”* → answered immediately (*“Mail (‘Inbox’) is on another Space”*).
- *“Switch to the Pricing tab”* (spoken while in Terminal) → resolves to Safari on the right display instead of failing on Terminal.
- *“Put this on my other monitor”* / *“What's on the right screen?”* → grounded directly in `displays` + `WindowNode.displayID`.
- *“Export this as PDF”* → matched against `AppNode.menus` (`File → Export as PDF…`).

---

## Phased implementation plan (100% Swift + local Core AI)

Built incrementally on top of Milestone 1 ([VoiceDesktopDirectory.swift](../AnemllAgentHost/VoiceDesktopDirectory.swift)) and Milestone 2 ([AgentPointer.swift](../AnemllAgentHost/AgentPointer.swift), [VoiceFusion.swift](../AnemllAgentHost/VoiceFusion.swift)):

1. **Phase 3A · Persistent Multi-Space & Multi-Display World Store (`DesktopWorldModel.swift`):**
   - Evolve `DesktopDirectory` into an `@MainActor` / actor-backed persistent store updated by `NSWorkspace` notifications (`activeSpaceDidChangeNotification`, app activation/launch/termination).
   - Add dual `CGWindowList` diffing (`.optionOnScreenOnly` vs `.optionAll`) to tag `.currentSpace(zOrder:)` vs `.otherSpaceOrMinimized`.
   - Map each window's frame to `NSScreen.screens` (`displayID` + relative position).
   - Retain last-seen `tabs` and `controls` per `(pid, CGWindowID)` across Space switches with explicit `lastSeenEpoch` staleness.
2. **Phase 3B · Cross-App Search & Lazy Window OCR Fallback (Hop 3):**
   - When Hop 1 (Directory + `AXMenuBar`) and Hop 2 (96-label rank-before-cut front-window AX) return no match:
     - Search other `WindowNode`s on the current Space (including cross-app tabs for known browsers) and then off-Space memory.
     - If the front `WindowNode` has `ScanReason` failures or sparse controls (`<= 3` labels on a large window, typical of Chrome/Electron/canvas), capture **one** in-memory window OCR frame via `ScreenCaptureBackend`, attach `ocrAnchors` to that `WindowNode`, and rank OCR text via `AgentLabels`.
   - Record every mismatch + rebuild attempt in `WorkingMemory.recentMismatches` and emit structured `CCTrace.event("world.mismatch", ...)` metrics (no screen text logged).
3. **Phase 3C · Compact Mental-Model Summary & Post-Action Diff Recovery:**
   - Feed the compact mental-model summary into Gemma E2B / local Qwen 35B escalation when Hops 1–3 remain ambiguous.
   - On `Receipt` mismatch (`Screen Unchanged` after an action), trigger one targeted subtree rebuild and re-diagnosis before reporting a concrete blocker.

---

## Acceptance checks

| Check | Pass bar |
|---|---|
| Off-Space window detection | Window moved to another Space is tagged `.otherSpaceOrMinimized` within `< 5 ms` via dual `CGWindowList` diff; `"Where is <app/window>?"` reports it is on another Space instead of failing. |
| Retained Space memory | Switching from Space A (Safari with 5 tabs) to Space B (Terminal) preserves Safari's last-seen tab summary tagged stale; asking about a Safari tab from Space B identifies it as off-Space and never executes against stale handles. |
| Multi-display attribution | Windows on two displays are tagged with the correct `displayID` and relative position (`main` / `left` / `right`). |
| Sparse-AX → OCR rebuild | On a synthetic or Electron window exposing `0` AX labels, mismatch diagnosis triggers a single in-memory OCR pass, attaches `ocrAnchors`, and surfaces the matching visible text read-only. |
| Retry & safety bounds | Read-only rebuild loop never exceeds 3 hops or `300 ms` local budget; zero actions run from cached/off-Space/OCR data without fresh live AX verification and required confirmation; zero raw screen text enters logs. |
