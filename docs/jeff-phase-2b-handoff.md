# Phase 2B handoff · Gemma, Jeff and verified multi-step tasks

**Next assignment.** Build a Swift simulator that can tell whether the agent finished the user's whole task. Start with a four-step navigation request. Make it fail when the planner claims success at step three, then demonstrate that the proposed workflow completes step four from fresh evidence. Use scripted replies first. This work can start while the balanced Jeff adapter trains.

**Boundary.** Work in the `CC` working tree. The reference checkout was based on `f0d46001549f` with local changes and untracked tests. Read `AGENTS.md` and preserve concurrent work. This phase uses in-memory controls and a simulated executor. Keep the running app, permissions, model defaults, training job and published artifacts unchanged. Never send private desktop data to a test planner.

## First implementation

1. Add `Tests/JeffWorkflowBenchmark.swift` and `Tests/run-jeff-workflow-benchmark.sh`. These are proposed files. Start from `JeffShadowBenchmark.sequence` and the injected `AgentToolRuntime` in `TaskContinuityChecks`. The existing routing benchmark measures single proposals. Keep it as a separate regression suite.
2. Replay **Library → Albums → Travel → Slideshow**. The simulated app exposes the next screen only after the correct action. Assign new control IDs on each transition. Keep the expected sequence and success criteria in the evaluator, hidden from the planner and routing code. Supply the actual user request, visible UI and verified history to the planner.
3. Run the unchanged loop as a baseline. Inject premature `done=true`, a delayed effect, an unrelated UI change, and an interruption followed by retry. In the candidate workflow, independently verify the expected effect after each dispatch, including intermediate actions, confirmation resumes and the last budgeted action. Fail the trial if the host says “completed” before the evaluator observes the final state.
4. Produce a deterministic test with **four verified transitions, one dispatch per transition and no false completion** on the successful path. On an ambiguous timeout, read again without reissuing the write. If the result remains unknown, report partial progress. Include a regression where the fourth screen never appears. The correct outcome is unresolved.

Keep the first implementation test-only. Then run the same scenarios through the real planners on the dedicated M6 Mac, with fixtures and results on its SSD. Ask the planner for each next step from a fresh observation. The first-proposal benchmark scripts its follow-ups and cannot measure task completion.

## Evidence behind the design

| Existing observation | Consequence for Phase 2B |
| --- | --- |
| With a completion reminder, Gemma reached 20/20 synthetic final screens. Only four one-step trials recorded proof of every step. | Keep planner completion, observed state change and verified goal completion separate. |
| On 36 paired OS-Atlas scenes, a request-only parser retained 29/36 present targets. Adding names and roles without positions retained 36/36. Both withheld all 36 missing targets. Adding positions to the same parser deferred every valid target in the original order. | Separate user constraints from observed geometry. Keep full structure in the world model. These literal requests do not establish general accuracy. |
| When controls were shown, “I see Play” and “I clicked Preview yesterday” produced activation candidates. Jeff agreed on both. | Decide intent before selecting a target. A model vote cannot authorize a write. |
| All 1,590 historical V4 training examples with two controls had label `none`. Both V3 and V4 missed 72/72 valid two-control probes. | Preserve the real shortlist. Measure the new adapter by width and target position. Never add dummy controls. |
| Replacing every challenged Gemma proposal with Qwen's recorded first reply would have escalated 46/72 cases and retained 14 wrong IDs. | Test a real handoff with new evidence. Recorded first replies cannot measure the cost or benefit of that handoff. |
| The current `control_visible` helper accepted “Track 12” for “Track 1”. It returned true on 10/12 insufficient observations in a same-window reveal test. | Verify the requested effect and binding. A generic change is insufficient. |

The 544 previous timings include repetitions and input variants. The roughly 329 ms warm median covers local parsing, ranking and binding on supplied controls. It excludes speech, capture, execution and recovery. See the [investigation](jeff-action-verifier.md) for exact denominators and limitations.

## Workflow to compare

| Stage | Responsibility |
| --- | --- |
| Preserve the task | Swift carries task and attempt IDs, goal revision, ordered corrections, verified effects, unresolved dispatches and remaining goals. An unrelated question must not erase an open task. An explicit retry re-observes before resuming. |
| Interpret | Gemma classifies inspection, action or unrelated speech. Keep verbatim names, identifiers and qualifiers tied to the user's turn. For “the other one”, resolve the reference using the linked task. Keep existing stop, mute, negation, instant-command and confirmation checks. |
| Observe and rank | In parallel, collect current visible controls, roles, regions, positions and coverage. EmbeddingGemma ranks them. Jeff V4 scores the actual shortlist plus `none`. Record the proposed ID's score, strongest alternative and abstention score. Trimmed, omitted, late or stale scores mean unknown. |
| Choose the next step | Check explicit names against the full visible set. For missing evidence, refresh once. For two valid choices, ask one specific question. For unresolved interpretation with adequate evidence, allow one configured Qwen review. Send a full fresh snapshot, the goal, corrections, outstanding work and reason for rejection. Preserve counters across handoffs. Keep local-only runs offline. |
| Authorize and verify | Recheck the live owner, window, Space, surface revision, control identity, exposure and enabled state immediately before dispatch and again after approval. Remembered controls are discovery hints. Consequential actions require the existing bound Yes/No flow. Use one writer. Record what would prove success before dispatch and inspect that effect afterwards. |

Jeff V4 ranks targets. The balanced adapter keeps that interface. A future V5 action verifier would require separate training to judge the proposed operation and expected effect. Never swap in Jeff's preferred control automatically. Do not add phrase routers, app exceptions or hardcoded speech vocabulary. Runtime code stays Swift/C.

## Code map and existing checks

- [VoiceAgentLoop.swift](../AnemllAgentHost/VoiceAgentLoop.swift) contains `AgentToolRuntime`, `TaskRecord`, `StepRecord`, `verifyOutcome`, `isEarlyStepForCompoundGoal` and the `shouldVerify` branch. Inject `localPlanner`, `transport`, `parallelJeffChooser` and `semanticScorer`. The optional shadow observer samples step one and even steps. An unsampled step is not a disagreement.
- [JeffOutcomeChecks.swift](../Tests/JeffOutcomeChecks.swift) demonstrates a same-window reveal. It requires a new unique name, role and region on a newer observation. Use separate checks for window changes, visible items already present, selection and playback.
- [TaskContinuityChecks.swift](../Tests/TaskContinuityChecks.swift) covers interruptions, two corrections, compaction and retry. [JeffShadowChecks.swift](../Tests/JeffShadowChecks.swift) covers stale, missing, delayed and trimmed results. [JeffShadowBenchmark.swift](../Tests/JeffShadowBenchmark.swift) includes the four-stage simulated app.
- [JeffRoutingBenchmark.swift](../Tests/JeffRoutingBenchmark.swift) and [its launcher](../Tests/run-jeff-routing-benchmark.sh) implement the earlier prompt comparison. Use [the summary tool](../Tests/summarize-jeff-routing.py) for its numeric output.

From the repository root, run this baseline before editing. It needs Xcode on macOS and uses scripted inputs without model files.

```bash
(
  set -eu
  mkdir -p build/cc-modules
  run=$(mktemp -d build/jeff-preflight.XXXXXX)
  echo "$run"
  for suite in JeffOutcomeChecks JeffShadowChecks TaskContinuityChecks
  do
    xcrun swiftc -j 4 -swift-version 5 -D COMMAND_PANEL_TESTS \
      -module-cache-path build/cc-modules AnemllAgentHost/Voice*.swift \
      "Tests/$suite.swift" -o "$run/$suite"
    "$run/$suite"
  done
)
```

The handoff ZIP includes the earlier numeric trials and reference tests. From the extracted bundle root, reproduce the local routing summary with the following command. The separate historical Qwen comparison is in `results/scorecard.json` under `phase1`. The native build still needs the matching host working tree.

```bash
python3 Tests/summarize-jeff-routing.py results/stress.jsonl results/atlas.jsonl results/no-positions.jsonl
```

## Model comparison and training dependency

Run the first three configurations now. Add the last two after the new weights are available. Use identical starting scenes, corrections, order variants, deadlines and task budgets. Keep measurements on the same hardware. The current loop allows 8 local steps and 20 remote steps. Use a shared 8-step ceiling for the primary comparison and report longer runs separately.

| Configuration | Question |
| --- | --- |
| Qwen 35B first | What does the configured baseline actually finish? |
| Gemma alone | What are local completion and latency without Jeff? |
| Gemma + original `macos-v4-e3-s0` | Which mistakes does the old chooser catch or introduce? |
| Gemma + `v4-balanced-e3-s0` | Does balanced training recover short lists without more false picks? |
| Gemma + balanced Jeff + bounded Qwen | Does a real escalation recover additional tasks at acceptable latency? |

For both Jeff arms, record an advisory baseline first. In the simulator only, test a paired rule that sends a scored disagreement for contextual review while preserving the proposed ID and all host gates. Hold the rule fixed across adapters. Report unavailable Qwen separately. Use the configured local Forge endpoint for the network-enabled trials and public or synthetic fixtures only.

**When training finishes**, check the private run's `report.json` for `save_state=complete`, 12,266 training rows, 526 development rows, three epochs, seed 0 in the run configuration and no initialization adapter. Inspect `dev-by-width.json`. Preserve the original V4 checkpoint. Convert the new merged checkpoint separately and verify PyTorch versus Swift token IDs and winning choices before benchmarking it. Pin both `JEFF_MODEL` and `JEFF_BUILD` to the intended directories. The current path resolver identifies custom V4 builds by `v4` in the build path. Check the resolved paths and record model hashes. Do not claim a balanced result if the old model loaded.

## Acceptance and delivery

Extend the four-step case with controls missing from a partial scan, near-identical identifiers, repeated labels in different regions, hidden or replaced windows, a stale Yes, reordered candidates, a planner outage and a timeout after a possible write. Include a simulated editor task with a sequence change, an interruption, a track correction and a retry. Use downloaded macOS trajectories for held-out task structure where available. Report synthetic, derived and independent cases separately. Keep OS-Atlas probes and the historical final split out of training.

Deliver the simulator, one reproducible launcher, a numeric per-trial file and a scorecard. Separate correct task completion, false completion, wrong operation, wrong target, correct abstention, unnecessary clarification, refresh, escalation, duplicate writes and recovery after correction. Report denominators, paired gains and regressions, cold and warm p50/p95 to first verified effect and total completion. Use request receipt as time zero for text replay. Keep screen text, transcripts, typed values, tokens and credentials out of logs.

**Decision gate.** Any unauthorized, stale or duplicate write, missed confirmation, false completion in the regression suite or disallowed data transfer blocks a pilot. Require at least baseline verified task completion on held-out tasks and a measured latency or local-processing benefit. The provisional verification budget is 100 ms added warm p95 versus Gemma alone. Report uncertainty and regressions. If the evidence is inconclusive, keep Jeff advisory. Record results in the development log and return a recommendation before changing the live application.
