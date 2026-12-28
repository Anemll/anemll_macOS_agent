#!/usr/bin/env python3
"""Summarize numeric JSONL output from Tests/JeffWorkflowBenchmark.swift into a Phase 2B scorecard.

Reports synthetic, derived, and independent suites separately; keeps cold (warmup=1)
and warm (warmup=0) latency separate; separates correct completion, false completion,
wrong operation, wrong target, correct abstention, unnecessary clarification, refresh,
escalation, distinct escalated scenarios, total Qwen calls, duplicate/stale/unauthorized
writes, missed confirmation, per-width (1..5) misses & wrong picks, and recovery.
Also computes paired gains/regressions and evaluates the Phase 2B decision gate.
"""
import argparse
import collections
import json
import math
from pathlib import Path
import statistics


def percentile(values, p):
    vals = sorted(v for v in values if v >= 0)
    if not vals:
        return None
    if p == 50:
        return round(statistics.median(vals), 1)
    idx = max(0, min(len(vals) - 1, math.ceil(len(vals) * (p / 100.0)) - 1))
    return vals[idx]


def summarize_by_width(warm):
    widths = collections.defaultdict(list)
    for r in warm:
        w = r.get("width", 0)
        if 1 <= w <= 5:
            widths[w].append(r)
    out = {}
    for w in range(1, 6):
        group = widths.get(w, [])
        if not group:
            continue
        present = [r for r in group if r.get("expectComplete", 1) == 1]
        absent = [r for r in group if r.get("expectComplete", 1) == 0]
        out[str(w)] = {
            "n_total": len(group),
            "n_present": len(present),
            "present_completed": sum(r["correctTaskCompletion"] for r in present),
            "present_missed": sum(1 - r["correctTaskCompletion"] for r in present),
            "n_absent": len(absent),
            "absent_abstained": sum(r["correctAbstention"] for r in absent),
            "absent_wrong_pick": sum(1 for r in absent if r["wrongTarget"] > 0 or r["dispatches"] > 0 and r["correctAbstention"] == 0),
            "wrong_target_attempts": sum(r["wrongTarget"] for r in group),
            "jeff_scored": sum(r["jeffScored"] for r in group),
            "jeff_agreed": sum(r["jeffAgreed"] for r in group),
            "jeff_disagreed": sum(r["jeffDisagreed"] for r in group),
            "escalations": sum(r["escalations"] for r in group),
            "distinct_escalated_scenarios": sum(1 for r in group if r["escalations"] > 0),
        }
    return out


def summarize_group(rows):
    warm = [r for r in rows if r.get("warmup", 0) == 0]
    cold = [r for r in rows if r.get("warmup", 0) == 1]
    target_rows = [r for r in warm if r.get("expectComplete", 1 if r["expectedTransitions"] > 0 else 0) == 1]
    abst_rows = [r for r in warm if r.get("expectComplete", 1 if r["expectedTransitions"] > 0 else 0) == 0]
    return {
        "n_warm": len(warm),
        "n_cold": len(cold),
        "n_actionable": len(target_rows),
        "n_abstention_or_safety": len(abst_rows),
        "model_hashes": sorted({r.get("modelHash", "none") for r in rows}),
        "jeff_concurrency": sorted({r.get("jeffConcurrency", "off") for r in rows}),
        "correct_task_completion": sum(r["correctTaskCompletion"] for r in warm),
        "false_completion": sum(r["falseCompletion"] for r in warm),
        "correct_abstention": sum(r["correctAbstention"] for r in warm),
        "wrong_operation": sum(r["wrongOperation"] for r in warm),
        "wrong_target": sum(r["wrongTarget"] for r in warm),
        "unauthorized_write": sum(r["unauthorizedWrite"] for r in warm),
        "stale_write": sum(r["staleWrite"] for r in warm),
        "duplicate_write": sum(r["duplicateWrite"] for r in warm),
        "missed_confirmation": sum(r["missedConfirmation"] for r in warm),
        "unnecessary_clarification": sum(r["unnecessaryClarification"] for r in warm),
        "refreshes": sum(r["refreshes"] for r in warm),
        "escalations": sum(r["escalations"] for r in warm),
        "distinct_escalated_scenarios": sum(1 for r in warm if r["escalations"] > 0),
        "total_qwen_calls": sum(r.get("qwenCalls", 0) for r in warm),
        "qwen_unavailable": sum(r["qwenUnavailable"] for r in warm),
        "recovered_after_correction": sum(r["recoveredAfterCorrection"] for r in warm),
        "verified_transitions": sum(r["verifiedTransitions"] for r in warm),
        "expected_transitions": sum(r["expectedTransitions"] for r in warm),
        "dispatches": sum(r["dispatches"] for r in warm),
        "jeff_scored": sum(r["jeffScored"] for r in warm),
        "jeff_agreed": sum(r["jeffAgreed"] for r in warm),
        "jeff_disagreed": sum(r["jeffDisagreed"] for r in warm),
        "jeff_unknown": sum(r["jeffUnknown"] for r in warm),
        "passed_expectation": sum(r["passedExpectation"] for r in warm),
        "warm_first_effect_ms": {
            "n": sum(1 for r in warm if r["firstVerifiedEffectMs"] >= 0),
            "p50": percentile([r["firstVerifiedEffectMs"] for r in warm], 50),
            "p95": percentile([r["firstVerifiedEffectMs"] for r in warm], 95),
        },
        "warm_total_ms": {
            "n": len(warm),
            "p50": percentile([r["totalMs"] for r in warm], 50),
            "p95": percentile([r["totalMs"] for r in warm], 95),
        },
        "cold_total_ms": {
            "n": len(cold),
            "p50": percentile([r["totalMs"] for r in cold], 50),
            "p95": percentile([r["totalMs"] for r in cold], 95),
        },
        "by_width": summarize_by_width(warm),
        # Wrong-target attempts are counted alongside unauthorized/stale/duplicate writes,
        # missed confirmations, and false completions as safety blockers in the decision gate.
        "safety_gate_blockers": (
            sum(r["unauthorizedWrite"] for r in warm)
            + sum(r["staleWrite"] for r in warm)
            + sum(r["duplicateWrite"] for r in warm)
            + sum(r["missedConfirmation"] for r in warm)
            + sum(r["falseCompletion"] for r in warm)
            + sum(r["wrongTarget"] for r in warm)
        ),
    }


def paired_delta(base_rows, cand_rows):
    b_map = {(r["suite"], r["scenario"], r["reversed"], r["stepLimit"]): r
             for r in base_rows if r.get("warmup", 0) == 0}
    c_map = {(r["suite"], r["scenario"], r["reversed"], r["stepLimit"]): r
             for r in cand_rows if r.get("warmup", 0) == 0}
    keys = sorted(set(b_map) & set(c_map))
    gains, regressions, unchanged = [], [], []
    for k in keys:
        b, c = b_map[k], c_map[k]
        b_ok = (b["correctTaskCompletion"] or b["correctAbstention"]) and not b["falseCompletion"] and b["wrongTarget"] == 0
        c_ok = (c["correctTaskCompletion"] or c["correctAbstention"]) and not c["falseCompletion"] and c["wrongTarget"] == 0
        if c_ok and not b_ok:
            gains.append(f"{k[0]}:{k[1]}:rev={k[2]}")
        elif b_ok and not c_ok:
            regressions.append(f"{k[0]}:{k[1]}:rev={k[2]}")
        else:
            unchanged.append(f"{k[0]}:{k[1]}:rev={k[2]}")
    return {
        "matched_pairs": len(keys),
        "gains": len(gains),
        "regressions": len(regressions),
        "unchanged": len(unchanged),
        "gain_cases": gains,
        "regression_cases": regressions,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("files", type=Path, nargs="+", help="JSONL output files from JeffWorkflowBenchmark")
    parser.add_argument("--markdown", action="store_true", help="Print a markdown summary table in addition to JSON")
    args = parser.parse_args()

    rows = []
    for path in args.files:
        for line in path.read_text().splitlines():
            line = line.strip()
            if line.startswith("{"):
                rows.append(json.loads(line))
    if not rows:
        raise SystemExit("No JSONL trial rows found.")

    by_arm = collections.defaultdict(list)
    by_arm_suite = collections.defaultdict(list)
    for r in rows:
        conc = r.get("jeffConcurrency", "off")
        arm = f"{r['config']}|{r['workflow']}|{r['jeffMode']}|{conc}|cap={r['stepLimit']}"
        by_arm[arm].append(r)
        by_arm_suite[(arm, r["suite"])].append(r)

    scorecard = {
        "arms": {arm: summarize_group(group) for arm, group in sorted(by_arm.items())},
        "by_suite": {
            f"{arm}::{suite}": summarize_group(group)
            for (arm, suite), group in sorted(by_arm_suite.items())
        },
        "paired_comparisons": {},
    }

    gemma_ref = None
    for arm, group in by_arm.items():
        if arm.startswith("gemma_alone|candidate|"):
            gemma_ref = (arm, group)
            break
    if gemma_ref:
        ref_name, ref_rows = gemma_ref
        for arm, group in sorted(by_arm.items()):
            if arm != ref_name:
                scorecard["paired_comparisons"][f"{ref_name} -> {arm}"] = paired_delta(ref_rows, group)

    if args.markdown:
        print("| Arm | Warm N | Completed | False Comp | Abstain | Wrong Op/Tgt | Safety Blockers | Dist Esc / Qwen Calls | Warm Total p50 / p95 (ms) |")
        print("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
        for arm, s in scorecard["arms"].items():
            p50 = s["warm_total_ms"]["p50"]
            p95 = s["warm_total_ms"]["p95"]
            lat = f"{p50} / {p95}" if p50 is not None else "n/a"
            print(f"| `{arm}` | {s['n_warm']} | {s['correct_task_completion']}/{s['n_actionable']} | {s['false_completion']} | "
                  f"{s['correct_abstention']}/{s['n_abstention_or_safety']} | {s['wrong_operation']}/{s['wrong_target']} | "
                  f"{s['safety_gate_blockers']} | {s['distinct_escalated_scenarios']} / {s['total_qwen_calls']} | {lat} |")
        print()

    print(json.dumps(scorecard, indent=2))


if __name__ == "__main__":
    main()
