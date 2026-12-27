# Recent commands and retry

**Feature specification · Stage 6, Phase 2 · Proposed for the macOS command panel**

The reference build is 0.5.2 (32). The interactive preview demonstrates the interaction. Build 32 has no Recent view. This specification extends the [architecture](CC-architecture.md) and [agentic loop](CC-agentic-loop.md).

## What the user can do

**Retry the highlighted request from the last verified point.** The user can see what the agent heard, inspect a failure, correct the goal and resume without reconstructing a conversation. Selecting a row has no desktop effect.

| Interaction | Behavior |
|---|---|
| **Recent** in the floating panel | Expand or collapse a numbered list of recent requests. Keep the current selection visible when collapsed. Show the app, short goal, outcome and time. A highlight and checkmark identify the selected row independently of color. |
| Click a row, use ↑/↓ or a visible number | Select the request and show its original safe transcript or typed text, the chosen revision and its last attempt. Announce the row number, title and outcome to VoiceOver. Only intercept shortcuts while the panel has keyboard focus and the editor is inactive. |
| **Why?** | Expand the last attempt's evidence in place. Show the last verified step, what the agent tried, what it observed, what remains and a suggested recovery. Let the user inspect earlier attempts under the same request. Opening this view performs no capture, model call or action. |
| **Edit** | Start with the selected wording. Highlight a possible mishearing if there is evidence for one. Offer a one-click correction or free editing. **Original** restores the initial wording. **Use edit** saves a revision without running it. **Cancel** discards the draft. |
| **Retry** or ⌘↩ | Show the selected goal and destination. Start one new attempt after checking current state. For an ambiguous target, offer the plausible destinations or ask a short question. Keep the normal confirmation policy for consequential actions. |
| **Stop** or Escape | Cancel the in-flight attempt, invalidate pending approval and retain progress. In the editor, Escape discards the draft. Closing Recent leaves the panel and mic state alone. |

The failure bubble offers **Why?** and **Retry** bound to its own attempt, even if a newer turn arrives. The bubble can time out. The history row remains available. A user can also select a reported success and flag it as unfinished.

### Voice and selection

- “Retry number two”, “why did that fail?” and “try again, but use order history” are examples for the planner and tests. Use the same typed history operations for speech and UI. Do not add phrase matching, a verb list, site-specific routing or a desktop tool that replays arbitrary actions.
- Resolve an explicit reference first, then a deliberate visible selection. Without either, use the single unambiguous recent unfinished request. For multiple plausible requests, show a numbered choice. An unrelated new command starts its own task. A complaint alone can dispute a result and request an explanation without authorizing a write.
- Freeze the mapping from visible numbers to task IDs while the list is open or a spoken choice is in progress. A new turn cannot change what “two” means. Resolve once against that list version. If the entry expired, ask for a new selection. Disable Retry while a prior attempt is running.
- Keep “yes” and “no” bound to one live question. Selecting a different task, editing, stopping, dismissing or timing out invalidates pending approval. A saved transcript, a prior “yes” and a retry request grant no approval. Keep listening as configured and never dictate editor keystrokes into the target app.

### Worked example

The user asks to find bicycle tires in an order history. The transcript says “other history”. The agent opens the site, then a later attempt searches the browser's history. Keep the corrections and retries under one request.

| Panel field | Example |
|---|---|
| Selected request | Find bicycle tires · Store website · Incomplete |
| Heard | Open the store and search **other history** for bicycle tires |
| Why? | The site opened. The agent searched browser history. It never verified results in your orders. |
| Edit | Change “other history” to “order history” |
| Retry | Check the current site and selected account context, locate the order search field and verify the resulting query and scope. If the destination is still unclear, ask which history. |

An empty results page for the right query and scope is evidence that a search ran. Opening a site, finding a field or dispatching Return alone cannot establish that. An equivalent test must work with an app sidebar, a document search and a remote desktop.

## Ownership and data flow

```mermaid
flowchart TD
    Input["Final speech, typed input or panel selection"] --> Resolve["Resolve new task, explicit reference or clarification"]
    Resolve --> Store["Session history in Swift"]
    Store --> Panel["Recent and Why?"]
    Panel -->|Select or edit| Store
    Panel -->|Retry| Start["New attempt for one task revision"]
    Resolve -->|New request or resolved retry| Start
    Start --> Observe["Observe current app, window, surface and focus"]
    Observe --> Plan["Plan remaining work from goal and evidence"]
    Plan --> Gate{"Fresh target and authorization?"}
    Gate -->|Unclear| Ask["Ask or stop"]
    Gate -->|Allowed| Execute["Single Swift executor"]
    Execute --> Check["Check the requested outcome"]
    Check -->|Outstanding work within budget| Observe
    Check -->|Verified, partial, failed or uncertain| Store
    Ask --> Store
```

One Swift session store owns history. The panel renders a projection. The planner receives a bounded view of one request. The world model owns current desktop facts. A saved observation is always historical.

| Record | Required data and invariant |
|---|---|
| Request | Stable task ID, created time, input source, safe original wording, intended scope and success criteria. Independent of the transient voice generation ID, list position and window handle. |
| Revision | Task ID, revision ID, parent revision, user-approved wording and scope. Preserve the original. Changing target or payload invalidates incompatible progress. An unrelated goal gets a new task ID. |
| Attempt | Unique attempt ID, revision ID, timestamps, outcome, outstanding steps, rejected targets, and links to safe evidence. Retry creates a child attempt. Clarification and confirmation resume only the bound attempt. |
| Step | Step ID, operation class, intended effect, sanitized target description, observation revision, dispatch status, observed effect and reason code. Distinguish proposed, dispatched, verified, contradicted and unknown. No executable closure belongs in history. |

### Execution contract

1. **Admit once.** Record final commands at the common typed and spoken boundary, including instant and offline paths. Exclude speech partials, chatter, muted audio, empty entries and bare confirmations. Preserve the original task when reporting a failure. Give a review, clarification or repeat its own event under that task.
2. **Choose explicitly.** Before a generic continuation, resolve the task reference. Expose only short safe candidate summaries when needed. Qwen can propose a reference, correction or new goal. Swift checks the list version, request, revision and user intent. If uncertain, ask. A failed task must never capture every subsequent request.
3. **Re-observe.** Start each retry with a fresh snapshot. Preserve intended app, nested surface and destination. Reacquire visible targets by identity and current evidence. A remembered window can guide discovery. Never reuse old coordinates, focus, tabs by index, control IDs, AX handles or permission grants.
4. **Reconcile effects.** Keep verified steps that still satisfy the edited goal. Recheck uncertain effects before any write. If an earlier send, payment, delete, paste or submit might already have succeeded, inspect a safe receipt or stop and explain the uncertainty. Never silently repeat it. Any new consequential action still needs a fresh, target-bound Yes/No.
5. **Plan and execute.** Give Qwen the selected goal, scope, pending work, relevant outcomes, rejected options and current observation. Rank fresh targets locally. Keep Jeff advisory. Use the normal safety gate, serialized executor and pre-dispatch focus check. A retry on an already satisfied goal reports that finding. Repeating an intentional relative action such as scrolling requires an explicit repeat and fresh focus.
6. **Verify and finish.** Record dispatch before waiting for its outcome. A model reply, a tool receipt, a changed revision and an elapsed timer do not prove success. Check every required effect, including the last step and confirmed actions. A final read-only verification can run after the eight-step planning budget. On exhaustion, return a partial or unverified result. Stop repeated actions when the same target and observation produce no progress.
7. **Commit atomically.** Match every callback to the current task, revision, attempt and generation. Reject late callbacks and duplicate button or speech events. Cancellation after dispatch records an unknown effect until reconciled. A transport retry or server switch must never replay a dispatched write. Keep only one live executor and one pending confirmation.

### Results and diagnosis

| Result | Meaning |
|---|---|
| In progress | Planning, acting or checking a result. Show the existing activity indicators and Stop. |
| Needs input | A target, scope or confirmation is unresolved. Show the specific question. Expired approvals cannot be restored. |
| Incomplete | Some requested effects are verified and work remains. Show the next missing effect. |
| Failed | Evidence identifies a blocking error. Show its stage and recovery option. |
| Unverified | An effect may have happened. Obtain evidence before repeating. |
| Stopped | An attempt was cancelled or declined. Preserve any outstanding uncertainty about dispatched actions. |
| Complete | The requested answer was delivered or every required action outcome was observed in the intended scope. A disputed outcome is eligible for review. |

**Why?** uses facts captured during the attempt. Examples include a missing target in a partial scan, different active window, low-confidence transcription, no observed change, model timeout, user cancellation or exhausted steps. Distinguish an observed mismatch from a suspected explanation. If no reason was recorded, say so. Never invent model reasoning or infer that an unobserved target does not exist.

### Privacy and responsiveness

- Proposed default for the first release is session-only memory with the ten most recent requests, three visible initially and up to three attempt summaries per request. Expand for older retained rows. Keep unresolved effects when pruning summaries. Never evict a running attempt. Clear on explicit history clear, session end, lock or app quit. Hiding the list or timing out a bubble does not clear history.
- Keep the existing five-minute automatic follow-up window separate from explicit history selection. After expiry a selected entry can supply its safe goal to a new attempt. It cannot restore authority or old screen facts. If safe reconstruction is impossible, require re-entry.
- Exclude private or secure content, secrets, raw audio, images, screen text, field values, clipboard contents, typed payloads and raw tool replies. Redact before storing, displaying or exporting. A restricted entry can show a generic reason with Retry disabled. History works with transcript logging off and never parses `CC.log`.
- Keep the full list local. Send only permitted, necessary context for a resolved task under the active data-sharing policy. Redacted items, historical images and entire transcripts never enter a remote prompt. No history additions to Whisper hints. Keep telemetry to opaque IDs, reason codes, timings and counts.
- Selection, editing and explanation read local data without waiting for inference. Target under 100 ms for opening Recent and Why? on a warm host. Compare first-step tokens and time to first action with one and ten entries. Unrelated history must not increase the planner prompt.

## Acceptance checks

Use scripted model replies and a recording executor before testing live. Assert the selected task, attempted operation count, target scope, result and evidence. These are requirements for implementation.

| Scenario | Required observation |
|---|---|
| Select an older command by click, arrow or spoken number while new input arrives | Same task ID each time. Selection, Why? and Edit dispatch zero desktop actions. |
| Edit a misheard destination, then cancel or apply | Cancel keeps the original. Apply creates a revision. Only Retry starts work. |
| Open a site and search. Planner says done immediately after opening | Search remains pending. Retry checks the site and resumes the search. No second tab if already open. |
| A clarification is followed by an unrelated question | Two task IDs. The question cannot complete the first goal. A later explicit retry returns to the first. |
| Move a window to another Space, change tabs, reorder duplicate rows or scroll within a window | Expired targets are discarded. Reacquire and verify the visible scope or ask. |
| Timeout after submit, approval expiry, double-click Retry, or concurrent voice and click | No duplicate write. No approval transfers. Report unknown delivery when necessary. |
| Eighth step, final confirmed tool, or planner claims success after an error | Verify the actual effect or show an honest unresolved result. |
| Preview, muted microphone, disabled logging, private field or session clear | No unintended input, wake-up, history leak, stale callback or hidden remote request. |
