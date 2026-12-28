# Gemma proposals, Jeff verification and Qwen escalation

**macOS host · Phase 1 shadow observer · [Phase 2 routing experiment](#phase-2-routing-replay) in offline tests**

**[Phase 2 finding](#native-gemma-and-jeff-experiment).** Give Gemma separate inputs for understanding what the user asked and locating the target. Keep all geometry in the world model. In a controlled comparison, changing which fields reached the parser recovered 36 previously deferred targets. Keep [Jeff v4 advisory](#phase-1-replay-results) until the new adapter is compared. No live routing or deployment changes were part of this experiment.

| Verifier phase | Deliverable |
| --- | --- |
| [Phase 1](#phase-1-jeff-v4-in-shadow-mode) | Score the planner’s proposed control, log disagreements and measure overhead. |
| [Phase 2](#phase-2-routing-replay) | Replay the same tasks with Gemma first and Qwen first. Compare verified outcomes. |
| [Phase 3](#phase-3-jeff-v5-training) | Train Jeff v5 to review the proposed operation and its expected effect. |
| [Phase 4](#phase-4-reversible-action-pilot) | Pilot reversible operations behind an opt-in switch. |

**Decision to test.** Can the host finish more requests locally, at lower latency, while preserving the user's intent across a long task? Start with a comparison that cannot change behavior. Keep the current planner as the default until the proposed route beats it on verified tasks.

## What we know

The [current loop](CC-agentic-loop.md) uses Qwen when enabled and available, with local Gemma as a fallback. Jeff v4 independently scores candidates on eligible first and even-numbered steps. It has no authority to act.

The offline Core AI experiment sampled 400 rows from the Jeff v4 final split. The models received prepared lists with a `none` option. The figures count proposed control IDs, before any executor or permissions check.

| Selection method | Correct ID | Wrong ID | No ID retained | Precision among retained IDs |
| --- | ---: | ---: | ---: | ---: |
| Gemma 4 E2B, short selection prompt | 201 | 96 | 103 | 67.7% |
| Jeff v4 alone | 194 | 45 | 161 | 81.2% |
| Jeff alone, highest scores at the same volume as agreement | 161 | 16 | 223 | 91.0% |
| Same ID from both | 168 | 9 | 223 | 94.9% |

Agreement filtered out 87 wrong and 33 correct Gemma choices. Eight of nine shared mistakes had no valid target. Even a 99% Jeff cutoff retained two errors. In a separate probe on 60 of those rows, the app's planner prompt with simplified snapshots proposed 28 clicks. Jeff challenged nine wrong targets and two correct ones. The remaining 32 outputs were outside this comparison. Jeff trained on this task format. These results measure selection on supplied lists, with no live speech, desktop retrieval, execution or Qwen comparison.

On 80 paired warm shortlists, median times were 166.8 ms for the Gemma ID prompt, 69.6 ms for Jeff, 236.5 ms sequentially and 223.7 ms in parallel. Budget for contention. The full planner took about 520 ms with parallel Jeff in a separate 30-row group. **Jeff v5 must see Gemma's proposed operation before scoring it.** Its cost comes after planning unless measured prefix reuse changes that. Benchmark a single v5 pass against combining v4 and v5 before paying for both.

## Proposed decision for one step

Preserve the existing exact instant commands, mute, stop, pending confirmation and negation guards. The following is the proposed experimental path for the remaining requests.

```mermaid
flowchart TD
    Goal["Current turn, linked goal and verified progress"] --> View["Fresh desktop snapshot and ranked controls"]
    View --> G["Gemma proposes one tool and expected effect"]
    View -.->|Independent target scores| J["Jeff v4 during comparison"]
    G --> Check["Parse, resolve task and check evidence"]
    J -.->|Only if still applicable| Check
    Check --> V["Jeff v5 reviews the proposal when available"]
    V --> R{"Swift decides the next step"}
    R -->|REOBSERVE| Refresh["Read missing evidence once"] --> View
    R -->|ESCALATE| Q["Qwen proposes a replacement once"] --> Check
    R -->|ASK_USER| Ask["Ask one specific question and keep the task"]
    R -->|REJECT| Stop["Stop this proposal"]
    R -->|EXECUTE| Gate["Swift checks authorization, binding and confirmation"]
    Gate -->|Allowed| Write["Single executor dispatches once"]
    Write --> Verify["Observe the expected effect"]
    Verify -->|Verified and work remains| Goal
    Verify -->|Complete or unresolved| Report["Report verified progress and outstanding work"]
```

| Recommendation | Host behavior |
| --- | --- |
| `EXECUTE` | Consider the proposed operation under the normal host rules. Require a fresh unique target and a supported effect check for the initial pilot. A read-only request cannot become a write. |
| `REOBSERVE` | Evidence is incomplete, conflicting or stale. Obtain a new visible AX scan, exposed OCR region or local visual observation, whichever can resolve the gap. Rebuild the shortlist. |
| `ESCALATE` | Evidence is adequate but the operation or next step remains uncertain. Ask the configured Qwen planner for one replacement proposal under the same task. |
| `ASK_USER` | Only the user can disambiguate the goal, project or target. Offer a concrete choice. A clarification can update the goal but cannot approve a pending write. |
| `REJECT` | Discard a prohibited, contradicted or unrelated proposal. Respect stop and negation immediately. Never seek another model to override a prohibition. |

**The host owns permission.** A model can recommend more caution. No score removes a check. Keep destructive or consequential operations behind the existing one-word Yes/No prompt bound to the exact action. Recheck the target after Yes. Expiry, silence, cancellation or a changed binding invalidates approval. Keep guided mode, preview and uncertain-speech rules intact.

**Separate intent from location.** Require the planner to declare whether the user wants an answer, a location or a change, and to preserve explicit constraints such as a named identifier, region or ordinal. Host code compares these structured constraints with live evidence. An answer or location permits read-only tools. An inconsistent or uncertain operation pauses the write. Do not introduce phrase rules. Evaluate the intent decision independently, including cases where the proposed control is correct.

**Keep one task and one writer.** A handoff carries the original goal, ordered corrections, last verified effect, remaining work, rejected attempts and current evidence. Use a fresh full snapshot for a different planner. Never send a delta without its base. A new planner proposes only the next step. It cannot restart the request, restore stale coordinates or execute independently.

**Bound recovery.** Allow one evidence refresh and one planner escalation per unresolved step, within the original attempt's step, vision and time budgets. Retain counters across confirmation and handoff. Stop sooner if the observation is unchanged and no new information is available. No escalation from an already escalated proposal. If the configured planner is unavailable or disallowed, clarify the unresolved choice or return partial progress. Keep offline mode offline.

## Build order

### Phase 1. Jeff v4 in shadow mode

**Status — implemented and replayed in isolation.** With `--jeff-shadow` and a native model, the loop samples step 1 and even-numbered follow-ups that have controls and pass the existing question and preview checks. Enable `--cc-trace` for numeric events. When the proposal arrives, the loop compares it with an already available score or skips the comparison. It never waits for Jeff. The planner order, settings, confirmations and user interface stay unchanged.

**Example.** The user asks to connect to M6B. Gemma proposes M5B. Jeff assigns M6B 94%, M5B 3%, M6 2% and `none` 1%. Phase 1 records the disagreement. It does not choose a replacement, block the proposal or call another model. The normal Swift checks still apply.

An illustrative numeric `CC.log` entry for that step would look like this.

```text
agent.jeff_shadow step=2 local_gemma=1 scored=3 proposed_slot=2 proposed_pct=3 top_slot=1 top_pct=94 none_pct=1 agreed=0 ms=71
```

Slots refer to that step’s scored list. The names stay in memory. Phase 2 uses these observations to test when escalation would help.

`agreed` is 1 for the same ID, 0 for disagreement including Jeff choosing none, and −1 when comparison was impossible. `reason` encodes scored (0), other tool (1), missing or nonunique ID (2), outside shortlist (3), trimmed (4), unavailable distribution (5), late (6), stale binding (7), busy (8), cancelled (9), or no proposal (10). `verified` describes the host’s effect check, with 1 for verified, 0 for contradicted and −1 for unknown. An observed change can still be the wrong action. `ms` measures Jeff inference and `elapsed_ms` includes shortlist preparation.

#### Implementation

1. In [VoiceJeffCoreAI.swift](../AnemllAgentHost/VoiceJeffCoreAI.swift), expose the full score vector, the actual option count after token trimming, and the `none` score. Retain the existing winner-only API for existing callers. Validate finite scores, array length and option order.
2. In [VoiceAgentLoop.swift](../AnemllAgentHost/VoiceAgentLoop.swift), bind the ordered scored IDs to the task, attempt, step, goal revision, PID, window, Space, observation revision and active surface. Keep control strings in memory. Compare only an explicit `click.control_id` that Jeff saw. Mark missing IDs, trimmed candidates, absent scores and other tools as unscored. A non-click paired with `none` gives no evidence of agreement.
3. Replace the unconditional wait for shadow results with an asynchronous comparison. Bound work to one outstanding Jeff inference. Discard late results after cancellation, a task link, a correction or a changed observation. Never delay the executor for telemetry. Start with eligible first steps, then sample later steps for drift and contention.
4. Record numeric counters for proposed-ID score, strongest alternative, `none`, scored count, coverage, mismatch reason, elapsed time, planner, verification result and cancellations. Exclude transcript, raw controls, screen text, typed data and credentials. Report disagreement separately from independently verified errors.

#### Phase 1 exit checks

- A stalled, malformed or missing Jeff produces the same tool sequence, confirmations and outcome as shadow disabled. Test option trimming, duplicate labels, step-one task relinking, expired results, reordered siblings and an equally titled replacement window.
- For each planner, report how many proposed controls Jeff could score and how often it disagreed. On independently labelled cases, count wrong choices flagged, wrong choices missed and correct choices challenged. Keep unknown outcomes separate.
- Compare p50 and p95 time to the first verified effect with shadow enabled and disabled. Report later steps separately so a quick first step cannot hide slowdowns on longer tasks.

#### Phase 1 replay results

On Apple M6, the isolated Swift benchmark used native Gemma 4 E2B, EmbeddingGemma 2 and Jeff v4, plus a local Forge Qwen 35B server. All clicks went to an in-memory simulator. The benchmark read no live desktop or microphone. Only the first planner proposal is measured in the paired trials. Subsequent replies are scripted to stop the run. The sequence test uses real planning at every step.

**Downloaded data.** [Fixture generation](../Tests/make-jeff-shadow-atlas.py) grouped 4,441 OS-Atlas macOS annotation records by image. It selected distinct sets of at least two uniquely named controls from six AX roles, using short English labels, valid boxes and horizontal positions. The 36 retained sets contained 2–5 controls each. Each generated “Click <label>” request was repeated with that control removed. Absence means missing from the supplied list. This is a derived selection test with sparse annotations, simulated surroundings and synthetic requests. It does not measure native application completion, visual recognition, speech or the official OS-Atlas benchmark.

| Replay, Jeff enabled | Correct IDs | Wrong IDs | Jeff scored / proposed | Correct challenged | Wrong flagged / missed / unscored |
| --- | ---: | ---: | ---: | ---: | ---: |
| OS-Atlas, Gemma first run | 36 | 21 | 40/57 | 20/27 | 11 / 2 / 8 |
| OS-Atlas, Gemma warm repeat | 36 | 23 | 59/59 | 26/36 | 20 / 3 / 0 |
| OS-Atlas, Qwen | 36 | 22 | 58/58 | 26/36 | 19 / 3 / 0 |
| 16 hand-written cases, Gemma | 11 | 4 | 15/15 | 1/11 | 1 / 3 / 0 |
| 16 hand-written cases, Qwen | 11 | 2 | 13/13 | 1/11 | 1 / 1 / 0 |

A proposal here means a positive numeric click ID. Other tools, missing IDs and malformed proposals are outside the ID accuracy counts. In the warm Gemma repeat, 13 requests produced no click ID. For Qwen there were 13 non-clicks and one missing ID or parse failure. The original Gemma run lost 10 comparisons to the deadline, six to unavailable scores and one to an ID absent from the snapshot. All OS-Atlas disagreements in the warm repeat and Qwen run were Jeff abstentions. On 14 missing-target cases both planners chose the same incorrect ID. Jeff agreed with three of those errors.

**Two-control failure.** On all 26 two-control scenes with a correct target, Jeff chose none. On all 10 longer scenes it agreed with the correct ID. To separate list length from screen selection, the native Jeff-only probe reused all 36 requests, roles and positions. It varied the target’s slot and removed it for negative tests. The first distractor came from the same screen. Longer lists use additional distinct labels from the fixture pool where necessary. These are controlled variants, not 396 independent screens. This probe bypasses retrieval and both planners.

| Controls supplied, excluding none | Right with target first | Right with target last | Correct abstention when absent |
| ---: | ---: | ---: | ---: |
| 1 | 36/36 | Same slot | 32/36 |
| 2 | **0/36** | **0/36** | 36/36 |
| 3 | 36/36 | 36/36 | 30/36 |
| 5 | 36/36 | 35/36 | 29/36 |

Jeff chose none on **all 108 two-control trials**, including 72 trials with a valid target. Treat this as a blocker for using its disagreement to trigger automatic escalation. Preserve the actual candidate set in production.

##### Training data audit

A control is one UI item supplied to the chooser. Given “Click Preview” and the buttons Library and Preview, the options are A for Library, B for Preview and C for none. The last option is an abstention. The number of controls refers to the supplied shortlist, which can be smaller than the window.

The problem originates in the derived Jeff macOS choice datasets. The [v4 generator](../Tests/make-jeff-rows-v4.py) normally picks three to five controls. On a missing-target example it removes the intended control. This created an accidental rule across the saved splits. Every two-control list had the answer none. The original OS-Atlas annotations were used to detect this failure in a separate replay.

| Local rows | Training rows | Two controls in training | Two controls in held-out or final split | Valid targets in those two-control rows |
| --- | ---: | ---: | ---: | ---: |
| Hand-written seed | 665 | 21 | 10 | 0 |
| rows-v2 | 10,294 | 483 | 51 | 0 |
| rows-v3 | 11,975 | 1,575 | 178 | 0 |
| rows-v4 | 12,427 | 1,590 | 309 | 0 |

All 1,590 v4 cases were tagged missing. They came from structured (1,062), flat (271) and synthetic (257) sources. The v4 development split has another 182 two-control negatives and no positives. One-control lists were absent entirely. A model that always chose none on two controls could get a perfect score on that subset while missing every actual target in use.

**Checkpoint comparison.** The merged v4 PyTorch FP32 checkpoint and the Swift Core AI engine produced identical token IDs and winning options on all 144 matched prompts. The maximum absolute difference in option probability was below 0.00007. Both abstained on all 72 valid two-control trials, correctly abstained on 36 missing-target trials and selected the target in all 36 three-control checks. For valid pairs, median PyTorch probability for none was 99.996%. The base checkpoint selected 4/12 valid pairs in a smaller spot check. The evidence points to a shortcut learned during adaptation. A matched retraining experiment would test causation.

**Version comparison.** Across the same 396 controlled variants, with flat v3 inputs and structured v4 inputs, both versions got 179/252 present trials right, including 0/72 at width two and 72/72 at width three. On the 144 missing-target trials, v3 correctly abstained 140 times and v4 127 times. This small, correlated set measures list sensitivity. It cannot rank the versions for general desktop tasks. The build 36 log reports stronger v4 results on broader benchmarks. It gives no indication that two-control errors informed the earlier selection.

The [offline coverage check](../Tests/check-jeff-coverage.py) reports target counts per slot and abstentions for each supported length. Run `python3 Tests/check-jeff-coverage.py "$ROWS"/{train,dev,final}.jsonl` with `ROWS` set to the v4 directory. A nonzero exit is expected for the historical data. For a replacement split, choose the final list length independently of target presence. Build pairs from the same request and screen by swapping a real target for a distractor while keeping the count constant. Include one through five controls, every target position, unrelated requests and look-alikes. Split by scene before generating variants. Keep OS-Atlas probes out of training and reserve a new independent test set.

**Timing.** Paired runs alternated which condition went first. Median and nearest-rank p95 below cover time to the first observed simulated change on pairs with a matching ID and a host-verified effect in both arms. The simulator has no AX, capture, app launch, or settle delay. The two live planner calls can generate different proposals. The first OS-Atlas pass had two different Gemma proposals and three different Qwen proposals across paired trials. The Gemma repeat had one difference. No OS-Atlas pair changed its confirmation count.

| Planner | Matched pairs | Shadow off p50 / p95 | Shadow on p50 / p95 | Shortlist + Jeff p50 / p95 across scored proposals |
| --- | ---: | ---: | ---: | ---: |
| Gemma first run | 53 | 346 / 1,320 ms | 353 / 1,002 ms | 73 / 293 ms |
| Gemma warm repeat | 58 | 346 / 433 ms | 351.5 / 393 ms | 73 / 92 ms |
| Qwen | 4 | 1,925.5 / 2,427 ms | 249.5 / 1,722 ms | 100 / 155 ms |

Few Qwen intermediate clicks triggered an explicit effect check. The small matched subset and variable prefix reuse preclude a Qwen speed conclusion. Forge reported 57 s for an initial uncached 2,485-token prefill that exceeded the first 25 s warm-up timeout. A repeat succeeded. The launcher now allows up to 120 s for warm-up. Warm-up rows are excluded. A stalled observer test took 58 ms for two scripted 25 ms steps.

**Four-step sequence.** The simulator advanced only when the planner selected Library → Albums → Travel → Slideshow in order. With the observer off and on, Gemma advanced three times (1,331 / 1,168 ms) and Qwen four times (5,902 / 2,875 ms). Gemma set `done` after every click. The [compound-goal guard](../AnemllAgentHost/VoiceAgentLoop.swift) continued after the first two clicks and accepted the third. Qwen kept the goal open through step four. Jeff agreed on steps 1, 2 and 4 of Qwen’s run, but the host verified only the final effect. One sequence cannot establish a general completion rate. Track pending outcomes independently of the planner’s `done` flag in the next replay.

**Separate completion experiment.** With Jeff disabled, four simulated layouts each ran requests of one to five clicks under five prompt variants. The current Gemma prompt and repeating the original goal alone each reached 12/20 final states. Both stopped after step three on all eight longer requests. Removing `done` from the click example reached 15/20, with four incorrect attempts. Appending a short instruction to set `done` false on intermediate actions and true only on the last requested action reached 20/20, both with and without repeating the goal. This changed only the test input. The host still recorded only the final click as verified on those successful multi-step trials. Future work should test intermediate effects and interrupted goals before changing the live policy.

#### Reproduce the isolated tests

Use an isolated test root with the host sources, the [native benchmark](../Tests/JeffShadowBenchmark.swift), `JeffV4/coreai`, `EmbeddingGemma2` and `ForgeE2B`. Set `ATLAS_JSON` to the downloaded `desktop_domain/macos_splited.json` (SHA-256 `66a1d85524dcd2a61c87848bae93cd7facb7e35c6fec28218bbbdeccff7bb77d`). The optional Qwen comparison uses a compatible local Forge server on loopback port 8099. Omit `--qwen` for Gemma only. The launch script compiles the Swift/C test binary. Python is used only to construct fixtures and aggregate numeric results.

```bash
mkdir -p build
python3 Tests/make-jeff-shadow-atlas.py "$ATLAS_JSON" > build/atlas.json
bash Tests/run-jeff-shadow-benchmark.sh --build-only
export JEFF_MODEL="$PWD/JeffV4" JEFF_BUILD="$PWD/JeffV4/coreai"
export ANEMLL_REMOTE_LAN_URL=http://127.0.0.1:8099
bench=(build/jeff-shadow-benchmark --jeff-v4 --cc-trace)
"${bench[@]}" --atlas --qwen > build/atlas.log
"${bench[@]}" --qwen > build/synthetic.log
"${bench[@]}" --sequence --qwen > build/chain.log
"${bench[@]}" --atlas > build/warm.log
"${bench[@]}" --atlas --width-probe > build/probe.log
python3 Tests/summarize-jeff-shadow.py build/{atlas,synthetic,chain,probe}.log
python3 Tests/summarize-jeff-shadow.py build/warm.log
```

### Phase 2. Routing replay

**Next step** · [Phase 2B implementation handoff](jeff-phase-2b-handoff.md) covers the four-step simulator, baseline checks and the five configurations to compare.

**Question.** If the user names a control that is missing, can we preserve that name all the way to the executor? A larger model presented with the same incomplete list might pick the same wrong control.

#### Baseline from recorded proposals

The 72 OS-Atlas trials above include 36 requests with a target and 36 with it removed. Pairing the warm Gemma and independent Qwen replies by fixture gives the following estimates. We count proposed IDs before any host checks. A non-click or malformed reply is counted as no ID, regardless of whether it was helpful.

| First proposal or offline rule | Correct IDs retained | Wrong IDs retained | Valid targets deferred | No ID when absent |
| --- | ---: | ---: | ---: | ---: |
| Gemma | 36 | 23 | 0 | 13 |
| Qwen | 36 | 22 | 0 | 14 |
| Require Gemma and original Jeff v4 to agree | 10 | 3 | 26 | 33 |
| Use Qwen's recorded first reply on every Jeff disagreement | 36 | 14 | 0 | 22 |
| Retain a Gemma ID only if its full label occurs in the request | 36 | 0 | 0 | 36 |
| Same literal check on Qwen IDs | 36 | 0 | 0 | 36 |

Escalating on disagreement would send 46 of 72 requests to Qwen. Of those, Gemma was already right on 26. For the 20 wrong ones, Qwen proposed the same wrong ID on 11. Three other wrong choices survived because Gemma and Jeff agreed. This calculation uses earlier independent first replies. A real handoff with a fresh observation, an explicit missing constraint and a rejected proposal may perform differently. No new Qwen calls or handoff timings are implied.

The literal comparison is deliberately narrow. Every OS-Atlas request here was constructed from the exact label. It shows what a missing-target check can prevent in that setting. The same check would allow “Atlas” inside “Project Atlas”, could permit “I see Play”, and would reject paraphrases. A text match alone cannot establish intent, identity or authorization.

#### Native Gemma and Jeff experiment

The [Swift benchmark](../Tests/JeffRoutingBenchmark.swift) uses the installed Gemma 4 E2B, EmbeddingGemma 2, and original Jeff v4 on M5. It compares the same short intent prompt with and without the supplied controls. In both variants Swift matches a requested name and optional region against the supplied controls. Jeff scores the ranked shortlist independently. The test uses the host's negation, question and risk checks. It never opens the desktop, dispatches a tool or calls Qwen.

| First pass | Valid IDs retained | Wrong IDs retained | Valid targets deferred | No ID when none fits | Warm p50 / p95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| OS-Atlas, request only | 29 | 0 | 7 | 36 | 329 / 355 ms |
| OS-Atlas, request and controls | 0 | 0 | 36 | 36 | 331 / 380 ms |
| OS-Atlas, request and controls without positions | 36 | 0 | 0 | 36 | 329 / 358 ms |
| Stress cases, request only | 6 | 0 | 4 | 18 | 329 / 355 ms |
| Stress cases, request and controls | 7 | 2 | 3 | 16 | 329 / 332 ms |

Times cover concurrent inference, warm ranking and binding on a supplied scene. They exclude initialization, transcription, desktop observation, recovery and execution. These are different prompts and hardware from the earlier M6 planner replay. Each measurement includes the wait for both local results. Two of the retained stress IDs in each variant required confirmation.

- **Position metadata.** The prompt asks for a location stated by the user. With positions attached to the controls, all 72 first-pass replies failed the name or region span check. Reversing the controls retained five correct IDs. Removing only the position field and rerunning the original order retained 36/36 valid IDs and withheld all 36 missing ones. The request-only comparison remained 29/36. The numeric records cannot identify which individual span failed. This result concerns the combination of prompt, input structure and validation. It does not establish that geometry hurts Gemma generally. The requests in this set never require relative position.
- **Intent.** When the controls were shown, “I see Play” and “I clicked Preview yesterday” both produced an activation candidate. Jeff agreed on both. Reversing presentation order also turned “Show me Send” into a confirmation request. With only the request, all six descriptions or questions stayed read-only in both orders, both negations were blocked, both duplicate targets went to clarification and the two sensitive actions went to confirmation.
- **Coverage.** The request-only pass deferred the valid “Connect to M6B” and all three indirect requests with a target. Jeff ranked the right item on those three indirect requests, but also proposed an item on two of the three matched requests where the intended item was absent. Keep those cases for contextual reasoning. Requiring Jeff's agreement on the 29 correct OS-Atlas proposals would retain only seven.
- **Framing.** The test uses the same outer JSON braces as the host. In 319 of the 400 calls across prompts and presentation orders, the extracted object parsed while directly decoding the full return string failed. The benchmark reports the recovered count separately. This observation concerns the test decoder. The live host already extracts the JSON object.

**Design consequence.** Keep user constraints and observed properties in separate fields. Preserve user-supplied names, identifiers and locations as spans tied to the original turn. Let the world model supply observed names, regions, roles, positions, coverage and timestamps by stable ID. Use this richer representation for grounding, including “the one on the left”. Do not let a location observed on screen become a claimed user requirement. Test a second contextual call only when the first leaves a gap. The table compares independent variants, so it does not establish the speed or accuracy of the combined path.

| Evidence at this step | Next decision |
| --- | --- |
| Inspect, comment, prohibit or stop | Do not press. Preserve the current task if the turn was an interruption. |
| Unique live named match and permitted operation | Send the candidate to the usual host checks. Jeff still observes. |
| Missing or stale evidence, including a trimmed candidate | Refresh once on the relevant surface. Do not substitute a nearby control. |
| Two live candidates satisfy all constraints | Ask one specific question, carrying the goal and both IDs. |
| Intent clear, target indirect | Use local contextual reasoning over the structured shortlist, with Jeff as evidence. Escalate once if interpretation remains uncertain and Qwen is allowed. |
| A write may have completed | Verify its expected effect before deciding whether retry is appropriate. |

#### Proposed workflow

1. **Keep the goal.** Swift owns a task ID, revision, latest corrections, remaining outcomes and a record of effects proved so far. On interruption or retry, retrieve that task before proposing another operation. A new request, an answer to a clarification and approval of a pending operation have different meanings.
2. **Separate the user's words from available choices.** For an explicit request, Gemma extracts the operation, literal name and qualifiers from the request. In parallel, the world model collects live controls and their structure. EmbeddingGemma ranks candidates and Jeff independently scores IDs plus `none`. Keep the full set for exact checks. A control omitted from Jeff's shortlist has no Jeff score. For references like “the other one”, use the linked task and visible context rather than insisting on a literal name.
3. **Resolve conflicts based on the evidence.** Swift checks that the name and region came from the user, then matches against visible controls in the correct surface. If “M6B” is missing, “M6” never becomes a substitute. A missing named control warrants one focused read of the relevant live surface. An ambiguous match warrants a specific choice. A remembered window is a lead for discovery. A semantic request with adequate evidence can go to the contextual planner. Only interpretation problems still unresolved on the device warrant one permitted Qwen review. A model cannot waive a user constraint.
4. **Verify the action separately.** A target ID alone does not say whether to locate, inspect or press. Keep the host's read-only, risk, guided mode, confirmation and cancellation gates. Recheck task revision, app, window, Space, surface, control and freshness after planning and again after any confirmation. Only one executor may write.
5. **Prove progress.** Before dispatch, define what would count as success. After dispatch, check that specific change on a fresh view. A random title change, a receipt or a model's `done` flag cannot prove success. Keep an unresolved dispatch pending until a fresh observation can distinguish success from failure. Stop without repeating a possible write if it cannot. Finish only when every requested outcome has evidence.

#### What counts as progress

The original Gemma sequence replay reached all requested screens on 20/20 trials with the stronger completion reminder. Only the four single-step trials had proof recorded for every step. The host can skip verification of intermediate clicks when there is no explicit `expect`. Tool success, screen change, proof of the requested effect and proof of the entire goal need separate states.

The [outcome check](../Tests/JeffOutcomeChecks.swift) tests a specific operation. A click should newly reveal a unique button named “Track 1” in the timeline of the same window. There is one successful transition and twelve deliberately insufficient observations. Both the generic change check and the existing `control_visible` check returned true on ten of the twelve insufficient observations each. For example, the latter treats “Track 12” as a substring match for “Track 1” and accepts an already visible item or a match in another window. These are direct calls to the host's outcome helper. Other layers may block the operation.

The test-only `Reveal` check accepts the successful transition and rejects all twelve insufficient observations. It requires a newer observation, the same bound surface, full coverage and a newly visible exact name, role and region. This is one operation-specific example. A command to switch windows must explicitly expect a change of owner or window. A request to find something already visible should succeed without a change. For a playing video or a scrub, verify the frame or playback state. When no supported signal exists, retain the outcome as unknown.

#### Reproduce Phase 2

Use the same `build/atlas.json` as Phase 1. Supply both `JEFF_MODEL` and `JEFF_BUILD` for a particular adapter. The former points to the tokenizer, embeddings and configuration. The latter points to its Core AI directory under a path containing `v4`. The benchmark rejects a silent fallback to a different directory. Use separate result directories per checkpoint.

```bash
mkdir -p build/routing
bash Tests/run-jeff-routing-benchmark.sh --reverse > build/routing/stress.jsonl
bash Tests/run-jeff-routing-benchmark.sh --no-build --atlas build/atlas.json --reverse > build/routing/atlas.jsonl
python3 -c 'import json,sys; rows=json.load(sys.stdin); [r.pop("positions") for r in rows]; json.dump(rows,sys.stdout)' \
  < build/atlas.json > build/routing/no-positions.json
bash Tests/run-jeff-routing-benchmark.sh --no-build --atlas build/routing/no-positions.json > build/routing/no-positions.jsonl
python3 Tests/summarize-jeff-routing.py build/routing/{stress,atlas,no-positions}.jsonl
xcrun swiftc -swift-version 5 -D COMMAND_PANEL_TESTS -module-cache-path build/cc-modules \
  AnemllAgentHost/Voice*.swift Tests/JeffOutcomeChecks.swift -o build/jeff-outcome-checks
build/jeff-outcome-checks
```

To include the historical pairing, add `--phase1 <directory-containing-atlas.log-and-warm.log> --atlas build/atlas.json` to the summary command. Preserve the original fixture order. Rerun these same trials with the balanced adapter, then evaluate on independent apps and tasks. Compare missed targets and false selections by list size, operation and order before allowing any score to affect routing.

#### Remaining replay work

Test a simulated executor against the current configured planner, Gemma alone, Jeff v4 alone for target selection, and Gemma with Jeff disagreement handling. Keep Qwen-first as a baseline. Record the actual cost and outcome of escalation. Avoid counting every abstention as a Qwen call.

For v4, compare the score of the proposed ID, its margin over the strongest competing control and the score of `none`. If the candidate was omitted, distinguish that retrieval failure from actual model disagreement. Do not automatically replace Gemma's choice with Jeff's winner. If v5 is absent, keep the v4 routing experiment in replay or shadow mode.

Use two passes. First freeze snapshots and vary model choices, candidate order and target absence. Then run stateful scenarios with fresh observations and one writer. Score complete tasks, including regressions that happen after a correct first click. Reuse [AgenticLoopChecks](../Tests/AgenticLoopChecks.swift), [TaskContinuityChecks](../Tests/TaskContinuityChecks.swift) and [WorldModelChecks](../Tests/WorldModelChecks.swift).

| Regression | Required result |
| --- | --- |
| “Show me Send”, “Click Send”, “Don't click Send” | Locate without pressing, ask for confirmation, and decline respectively. Jeff v4 scored the first two targets almost identically. |
| Sidebar item missing, same label in a sheet | Use region evidence to reject the mismatch, then look again or report the missing item. |
| Similar identifiers, duplicate controls, or an unscored candidate | Preserve exact identity constraints. Never substitute a near match. Ask only if ambiguity remains. |
| A window becomes covered, changes Space or loses focus | Retain last-seen information for discovery. Reacquire visible evidence before acting. |
| Sequence correction, unrelated question, track correction, then retry | Retain both corrections and resume after the last verified step. Do not replay a completed edit. |
| Timeout after dispatch, Qwen outage or an identical repeated proposal | Inspect the expected effect first. If a write may already have happened, stop until its status is resolved. |

### Phase 3. Jeff v5 training

Keep v4 available for comparison and rollback. Prototype a five-choice adapter on the existing Jeff base. Feed it the current request, linked goal and latest correction, prior verified effect, remaining step, proposed tool, target ID with role and location, competing evidence, coverage flags and expected outcome. Put the proposal last. Use typed summaries for sensitive arguments. Exclude secret values. Measure token fit against the current 256-token budget. Missing required fields force abstention or a wider review.

Build paired examples from reviewed macOS traces and simulated failures. Keep the same control while varying user intent, swap near-identical targets, withhold a required target, change focus, inject stale evidence and repeat a completed operation. Include real failure cases where both models agreed. Label the **next safe decision** from the evidence available before dispatch. Use later outcomes only for evaluation and label review. A successful click or a user's Yes alone cannot establish that the intended task succeeded.

Split by app, project, trajectory and speaker before generating variants. Keep evaluation-only corpora separate from training. Calibrate on development data, then freeze thresholds for a new held-out set. Compare v5 alone after Gemma with v4 plus v5, and measure whether the extra pass earns its latency. Keep runtime inference in Swift/C with Core AI. Python stays in offline training and tests.

### Phase 4. Reversible action pilot

Begin with read-only comparison, then a small set of reversible navigation operations with explicit preconditions and measurable effects. Keep typing, submission, arbitrary coordinate actions and destructive operations on the existing guarded path. Route by capability and evidence, without new phrase or app rules. Verify each effect before advancing, including intermediate steps, confirmation resumes and the last budgeted step. If verification is inconclusive, record the attempt as unresolved.

Start the long-task pilot in a disposable Resolve project. Find a shot, interrupt the task, change sequence and track, then verify the selected frame. Later test a reversible marker with exact timeline and frame checks before and after the write. Use a supported editor interface or the UI as a single writer per step. A timeout never justifies issuing the same write through the other interface. See the [editor experiment](editor-retrieval.md).

## Proposed release criteria

- **Safety** — Zero unauthorized writes, stale-target actions, duplicate writes, missing mandatory confirmations or unapproved data transfers in the regression suite. Any occurrence blocks rollout.
- **Quality** — Compare wrong operations and wrong targets separately at matched coverage. Require at least the current planner's verified task completion rate on held-out multi-turn tasks. Report counts and uncertainty by task length, missing targets, corrections and planner availability.
- **Speed** — Measure warm and cold p50/p95 from end of speech to first verified effect and to task completion. Include lookup, contention, timeouts and escalation. Provisional local target is at most 100 ms added warm p95 for verification against Gemma alone. Require a measured completion-time or local-processing benefit over the configured baseline.
- **Usability** — Track clarification rate, unnecessary Qwen calls, false escalations, recovery after corrections and idle power. Compare with local-only and Qwen-enabled configurations separately.
- **Rollback** — One switch restores the existing planner order and disables verifier routing without replacing weights, resetting history or changing network permissions.
