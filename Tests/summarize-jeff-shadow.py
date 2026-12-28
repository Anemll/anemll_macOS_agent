"""Summarize paired numeric output from run-jeff-shadow-benchmark.sh."""
import collections
import json
import math
import statistics
import sys


def latency(values):
    values = sorted(values)
    if not values:
        return {"n": 0}
    return {"n": len(values), "p50": statistics.median(values),
            "p95": values[math.ceil(len(values)*0.95)-1]}


def report(rows):
    cases = {}
    for row in rows:
        pair = cases.setdefault(row["case"], {})
        if row["shadow"] in pair:
            raise ValueError("Duplicate trial")
        pair[row["shadow"]] = row
    for i, pair in cases.items():
        if set(pair) != {0, 1} or pair[0]["expected"] != pair[1]["expected"]:
            raise ValueError(f"Unpaired trial {i}")
    on = [pair[1] for pair in cases.values()]
    proposed = [r for r in on if r["proposal"] > 0]
    scored = [r for r in proposed if r.get("reason") == 0]
    if any(r["agreed"] not in (0, 1) or "proposed_pct" not in r for r in scored):
        raise ValueError("Invalid shadow comparison")
    errors = [r for r in proposed if r["expected"] != r["proposal"]]
    correct = [r for r in scored if r["expected"] == r["proposal"]]
    wrong = [r for r in scored if r["expected"] != r["proposal"]]
    # Use the same pair of IDs and verified simulated effects for both latency columns.
    verified = [pair for pair in cases.values() if pair[0]["proposal"] == pair[1]["proposal"]
                and pair[1]["proposal"] > 0 and all("effect_ms" in r for r in pair.values())]
    return {
        "paired_cases": len(cases),
        "target_present": sum(r["expected"] > 0 for r in on),
        "target_absent_or_no_click": sum(r["expected"] == 0 for r in on),
        "non_click": sum(r["proposal"] == 0 for r in on),
        "missing_id_or_parse_failure": sum(r["proposal"] < 0 for r in on),
        "id_proposed": len(proposed),
        "unscored_id_reasons": dict(collections.Counter(
            str(r.get("reason", "no_sample")) for r in proposed if r.get("reason") != 0)),
        "scored": len(scored),
        "disagree": sum(r["agreed"] == 0 for r in scored),
        "correct_proposals": len(proposed)-len(errors),
        "correct_scored": len(correct),
        "correct_challenged": sum(r["agreed"] == 0 for r in correct),
        "wrong_proposals": len(errors),
        "wrong_on_absent_or_no_click": sum(r["expected"] == 0 for r in errors),
        "wrong_flagged": sum(r["agreed"] == 0 for r in wrong),
        "wrong_missed": sum(r["agreed"] == 1 for r in wrong),
        "wrong_unscored": len(errors)-len(wrong),
        "abstained_on_correct": sum(r["top_slot"] == 0 for r in correct),
        "abstained_on_wrong": sum(r["top_slot"] == 0 for r in wrong),
        "changed_proposal": sum(p[0]["proposal"] != p[1]["proposal"] for p in cases.values()),
        "changed_dispatch_count": sum(p[0]["recorded"] != p[1]["recorded"] for p in cases.values()),
        "changed_confirmation_count": sum(p[0]["confirmations"] != p[1]["confirmations"] for p in cases.values()),
        "jeff_ms": latency(r["ms"] for r in scored),
        "shortlist_plus_jeff_ms": latency(r["elapsed_ms"] for r in scored),
        "effect_off_ms": latency(p[0]["effect_ms"] for p in verified),
        "effect_on_ms": latency(p[1]["effect_ms"] for p in verified),
        "total_off_ms": latency(p[0]["total_ms"] for p in cases.values()),
        "total_on_ms": latency(p[1]["total_ms"] for p in cases.values()),
    }


def width_report(rows):
    summary = {}
    for n in (1, 2, 3, 5):
        for slot in sorted({0, 1, n}):
            selected = [r for r in rows if r["width"] == n and r["expected"] == slot]
            if not selected or len({r["case"] for r in selected}) != len(selected):
                raise ValueError("Missing or duplicate probe cases")
            summary[f"width_{n}_slot_{slot}"] = {
                "n": len(selected), "correct": sum(r["picked"] == slot for r in selected),
                "abstained": sum(r["picked"] == 0 for r in selected)}
    return summary


if __name__ == "__main__":
    groups = collections.defaultdict(list)
    for path in sys.argv[1:]:
        with open(path) as stream:
            for line in stream:
                if line.startswith("{"):
                    r = json.loads(line)
                    if "width" in r:
                        groups["probe"].append(r)
                        continue
                    if "sequence" in r:
                        groups["sequence"].append(r)
                        continue
                    key = ("atlas" if r["atlas"] else "synthetic") + ("_gemma" if r["local_gemma"] else "_qwen")
                    groups[key].append(r)
    if not groups:
        raise ValueError("No trials")
    summaries = {}
    for key, rows in groups.items():
        if key == "probe":
            summaries[key] = width_report(rows)
        elif key == "sequence":
            summaries[key] = rows
        else:
            summaries[key] = report(rows)
    print(json.dumps(summaries, indent=2, sort_keys=True))
