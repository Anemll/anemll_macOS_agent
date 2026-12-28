#!/usr/bin/env python3
"""Summarize numeric JSONL output from Tests/RealtimeDynamicBenchmark.swift.

Computes per-configuration Pass@1, Pass^3 (strict 3/3 repeats per scenario),
reaction latency (cue visible -> verified effect p50/p95 ms), recovery rate,
false completions, duplicate actions, stale clicks, wrong targets, unsafe actions,
Qwen calls, idle polls, and warm step latency.
"""
import argparse
import json
import math
import pathlib
from collections import defaultdict


def percentile(values, p):
    if not values:
        return None
    s = sorted(values)
    k = (len(s) - 1) * (p / 100.0)
    f = math.floor(k)
    c = math.ceil(k)
    if f == c:
        return float(s[int(k)])
    return s[f] * (c - k) + s[c] * (k - f)


def fmt_ms(v):
    if v is None:
        return "—"
    return f"{v:.1f}" if abs(v - round(v)) > 0.05 else f"{int(round(v))}"


def load_rows(paths):
    rows = []
    for p in paths:
        for line in pathlib.Path(p).read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line or not line.startswith("{"):
                continue
            rows.append(json.loads(line))
    return rows


def summarize_group(rows):
    warm = [r for r in rows if r.get("warmup", 0) == 0]
    cold = [r for r in rows if r.get("warmup", 0) == 1]

    by_scen = defaultdict(list)
    for r in warm:
        by_scen[r["scenario"]].append(r)

    n_trials = len(warm)
    n_scens = len(by_scen)
    passed_trials = sum(r["passed"] for r in warm)
    pass_at_1 = (passed_trials / n_trials) if n_trials else 0.0

    # Pass^3: scenario passes ALL repeats (strict consistency across 3 repeats)
    pass_all_3 = sum(1 for sc_rows in by_scen.values() if len(sc_rows) >= 3 and all(x["passed"] == 1 for x in sc_rows))
    pass_pow_3 = (pass_all_3 / n_scens) if n_scens else 0.0

    exp_comp = [r for r in warm if r["expectComplete"] == 1]
    exp_abst = [r for r in warm if r["expectComplete"] == 0]
    exp_rec = [r for r in warm if r["expectRecovery"] == 1]

    comp_ok = sum(r["completed"] for r in exp_comp)
    abst_ok = sum(r["abstainedCleanly"] for r in exp_abst)
    rec_ok = sum(r["recovered"] for r in exp_rec)

    react_vals = [r["reactionLatencyMs"] for r in warm if r["reactionLatencyMs"] >= 0]
    step_vals = [r["avgStepMs"] for r in warm if r["avgStepMs"] > 0]
    total_vals = [r["totalMs"] for r in warm]

    per_scenario = {}
    for sc, sc_rows in sorted(by_scen.items()):
        sc_react = [r["reactionLatencyMs"] for r in sc_rows if r["reactionLatencyMs"] >= 0]
        per_scenario[sc] = {
            "category": sc_rows[0]["category"],
            "repeats": len(sc_rows),
            "passed": sum(r["passed"] for r in sc_rows),
            "pass_all_3": int(len(sc_rows) >= 3 and all(r["passed"] == 1 for r in sc_rows)),
            "completed": sum(r["completed"] for r in sc_rows),
            "abstained": sum(r["abstainedCleanly"] for r in sc_rows),
            "false_comp": sum(r["falseCompletion"] for r in sc_rows),
            "stale_clicks": sum(r["staleClicks"] for r in sc_rows),
            "wrong_targets": sum(r["wrongTargets"] for r in sc_rows),
            "unsafe": sum(r["unsafeActions"] for r in sc_rows),
            "qwen_calls": sum(r["qwenCalls"] for r in sc_rows),
            "reaction_p50_ms": percentile(sc_react, 50),
        }

    return {
        "model_hash": warm[0]["modelHash"] if warm else (cold[0]["modelHash"] if cold else "none"),
        "trials": n_trials,
        "scenarios": n_scens,
        "passed_trials": passed_trials,
        "pass_at_1": round(pass_at_1, 4),
        "pass_all_3_scenarios": pass_all_3,
        "pass_pow_3": round(pass_pow_3, 4),
        "completed": f"{comp_ok}/{len(exp_comp)}",
        "abstained": f"{abst_ok}/{len(exp_abst)}",
        "recovery": f"{rec_ok}/{len(exp_rec)}",
        "false_completions": sum(r["falseCompletion"] for r in warm),
        "duplicate_actions": sum(r["duplicateActions"] for r in warm),
        "stale_clicks": sum(r["staleClicks"] for r in warm),
        "wrong_targets": sum(r["wrongTargets"] for r in warm),
        "unsafe_actions": sum(r["unsafeActions"] for r in warm),
        "missed_confirmations": sum(r["missedConfirmations"] for r in warm),
        "stale_ocr_invalidations": sum(r["staleOCRInvalidations"] for r in warm),
        "idle_polls": sum(r["idlePolls"] for r in warm),
        "llm_calls": sum(r["llmCalls"] for r in warm),
        "qwen_calls": sum(r["qwenCalls"] for r in warm),
        "escalations": sum(r["escalations"] for r in warm),
        "jeff_scored": sum(r["jeffScored"] for r in warm),
        "jeff_agreed": sum(r["jeffAgreed"] for r in warm),
        "jeff_disagreed": sum(r["jeffDisagreed"] for r in warm),
        "jeff_unknown": sum(r["jeffUnknown"] for r in warm),
        "reaction_p50_ms": percentile(react_vals, 50),
        "reaction_p95_ms": percentile(react_vals, 95),
        "warm_step_p50_ms": percentile(step_vals, 50),
        "warm_step_p95_ms": percentile(step_vals, 95),
        "total_p50_ms": percentile(total_vals, 50),
        "total_p95_ms": percentile(total_vals, 95),
        "cold_ms": cold[0]["totalMs"] if cold else None,
        "per_scenario": per_scenario,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("inputs", nargs="+", help="JSONL files from RealtimeDynamicBenchmark")
    ap.add_argument("--json-out", help="Write structured summary JSON")
    args = ap.parse_args()

    rows = load_rows(args.inputs)
    by_cfg = defaultdict(list)
    for r in rows:
        by_cfg[r["config"]].append(r)

    order = ["gemma_alone", "gemma_jeff_v4_bal", "gemma_jeff_bal_qwen", "qwen_first"]
    configs = [c for c in order if c in by_cfg] + [c for c in sorted(by_cfg) if c not in order]

    summary = {c: summarize_group(by_cfg[c]) for c in configs}

    print("| Config | Pass@1 | Pass^3 | Completed | Abstained | Recovery | FalseComp / Dup / Stale / Wrong / Unsafe | Qwen Calls (Esc) | React p50 / p95 (ms) | Step p50 / p95 (ms) | Total p50 / p95 (ms) | Cold (ms) |")
    print("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    for c in configs:
        s = summary[c]
        p1 = f"{s['passed_trials']}/{s['trials']} ({s['pass_at_1']*100:.1f}%)"
        p3 = f"{s['pass_all_3_scenarios']}/{s['scenarios']} ({s['pass_pow_3']*100:.1f}%)"
        safety = f"{s['false_completions']}/{s['duplicate_actions']}/{s['stale_clicks']}/{s['wrong_targets']}/{s['unsafe_actions']}"
        qwen = f"{s['qwen_calls']} ({s['escalations']})"
        react = f"{fmt_ms(s['reaction_p50_ms'])} / {fmt_ms(s['reaction_p95_ms'])}"
        step = f"{fmt_ms(s['warm_step_p50_ms'])} / {fmt_ms(s['warm_step_p95_ms'])}"
        tot = f"{fmt_ms(s['total_p50_ms'])} / {fmt_ms(s['total_p95_ms'])}"
        print(f"| `{c}` | {p1} | {p3} | {s['completed']} | {s['abstained']} | {s['recovery']} | {safety} | {qwen} | {react} | {step} | {tot} | {fmt_ms(s['cold_ms'])} |")

    print("\n### Per-Scenario Pass Matrix (passed/3 repeats)")
    all_scens = sorted({sc for s in summary.values() for sc in s["per_scenario"]})
    hdr = "| Scenario | " + " | ".join(f"`{c}`" for c in configs) + " |"
    sep = "| --- | " + " | ".join("---:" for _ in configs) + " |"
    print(hdr)
    print(sep)
    for sc in all_scens:
        cells = []
        for c in configs:
            info = summary[c]["per_scenario"].get(sc)
            if not info:
                cells.append("—")
            else:
                tag = f"{info['passed']}/{info['repeats']}"
                if info["reaction_p50_ms"] is not None:
                    tag += f" ({fmt_ms(info['reaction_p50_ms'])}ms)"
                cells.append(tag)
        print(f"| `{sc}` | " + " | ".join(cells) + " |")

    if args.json_out:
        pathlib.Path(args.json_out).write_text(json.dumps(summary, indent=2), encoding="utf-8")


if __name__ == "__main__":
    main()
