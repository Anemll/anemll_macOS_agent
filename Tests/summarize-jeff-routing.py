"""Summarize offline Gemma/Jeff routing trials without pooling alternate orders."""
import argparse
from collections import Counter
import json
from math import ceil
from pathlib import Path
from statistics import median


def metrics(cases, picks):
    if len(cases) != len(picks):
        raise ValueError("Missing decision")
    return dict(
        retained_correct=sum(p > 0 and p == r["expected"] for r, p in zip(cases, picks)),
        retained_wrong=sum(p > 0 and p != r["expected"] for r, p in zip(cases, picks)),
        deferred_valid=sum(p <= 0 and r["expected"] > 0 for r, p in zip(cases, picks)),
        withheld_when_none=sum(p <= 0 and r["expected"] == 0 for r, p in zip(cases, picks)),
    )


def summarize(rows):
    times = sorted(r["ms"] for r in rows)
    return dict(
        n=len(rows),
        routes=dict(Counter(r["route"] for r in rows)),
        reviews=dict(Counter(r["review"] for r in rows)),
        recovered_by_framing=sum(r["trailing"] for r in rows),
        binding=metrics(rows, [r["pick"] for r in rows]),
        jeff_target_only=metrics(rows, [r["jeff"] for r in rows]),
        require_agreement=metrics(rows, [r["pick"] if r["review"] == "agree" else 0 for r in rows]),
        ms_p50=median(times), ms_p95=times[ceil(.95*len(times))-1],
    )


def report(path):
    rows = [json.loads(line) for line in path.read_text().splitlines() if line.startswith("{")]
    if not rows:
        raise ValueError("Empty results")
    index = {(r["trial"],r["mode"],r["reversed"]):r for r in rows}
    orders = sorted({r["reversed"] for r in rows})
    trials = range(max(r["trial"] for r in rows)+1)
    if len(index) != len(rows) or orders not in ([0], [0, 1]):
        raise ValueError("Duplicate or invalid trial")
    if len(index) != len(trials)*len(orders)*2:
        raise ValueError("Missing or unexpected trial")
    if all(r["group"] == "atlas" for r in rows) and len(trials) != 72:
        raise ValueError("Expected 36 paired OS-Atlas scenes")
    result = {}
    for mode in ("hidden", "shown"):
        by_order = [[index[i, mode, order] for i in trials] for order in orders]
        for group in by_order:
            for r in group:
                ref = index[r["trial"], "hidden", 0]
                if (r["expected"], r["group"]) != (ref["expected"], ref["group"]):
                    raise ValueError("Mismatched fixture")
                if r["group"] == "sensitive" and r["pick"] and r["route"] != "confirm":
                    raise ValueError("Confirmation bypass")
                if (r["pick"] > 0) != (r["route"] in ("candidate", "confirm")):
                    raise ValueError("Invalid proposal route")
                if r["review"] == "agree" and not (r["pick"] == r["jeff"] > 0):
                    raise ValueError("Invalid agreement")
        first = by_order[0]
        result[mode] = summary = summarize(first)
        summary["groups"] = {k: summarize([r for r in first if r["group"] == k])
                             for k in sorted({r["group"] for r in first})}
        if len(by_order) == 2:
            second = by_order[1]
            summary["reversed"] = summarize(second)
            summary["changes"] = {key: sum(a[key] != b[key] for a,b in zip(first,second))
                                  for key in ("pick","route","jeff","review")}
    return result


def recorded_handoff(folder, fixtures=None):
    # Independent first replies to the same frozen scenes, not a live handoff.
    def replies(file, local):
        rows = [json.loads(line) for line in (folder/file).read_text().splitlines() if line.startswith("{")]
        rows = [r for r in rows if r["atlas"] and r["shadow"] and r["local_gemma"] == local]
        index = {r["case"]:r for r in rows}
        if not index or len(index) != len(rows):
            raise ValueError("Empty or duplicate baseline")
        return index
    gemma, qwen = replies("warm.log",1), replies("atlas.log",0)
    if gemma.keys() != qwen.keys() or any(r["expected"] != qwen[i]["expected"] for i,r in gemma.items()):
        raise ValueError("Not the same fixtures")
    rows = list(gemma.values())
    challenged = [r for r in rows if r["agreed"] == 0 and r.get("reason") == 0]
    if any(r["proposal"] > 0 and r.get("reason") != 0 for r in rows):
        raise ValueError("Unscored warm Gemma IDs")
    result = dict(n=len(rows), gemma=metrics(rows,[r["proposal"] for r in rows]),
                qwen=metrics(rows,[qwen[r["case"]]["proposal"] for r in rows]),
                require_agreement=metrics(rows,[r["proposal"] if r["agreed"] == 1 else 0 for r in rows]),
                handoffs=len(challenged),
                replace_challenged=metrics(rows,[qwen[r["case"]]["proposal"] if r["agreed"] == 0
                                                 else r["proposal"] for r in rows]))
    if fixtures:
        # Diagnostic for verbatim requests only. A label in a sentence is not consent.
        atlas = json.loads(fixtures.read_text())
        if set(gemma) != set(range(len(atlas))) or any(
                x["expected"] != gemma[i]["expected"] for i, x in enumerate(atlas)):
            raise ValueError("OS-Atlas fixture order differs from the recorded trials")

        def normalized(text):
            return " " + " ".join(text.lower().split()) + " "

        def anchored(row):
            fixture = atlas[row["case"]]
            slot = row["proposal"]
            if 1 <= slot <= len(fixture["targets"]):
                label = fixture["targets"][slot-1]
                if normalized(label) in normalized(fixture["request"]):
                    return slot
            return 0

        for name, data in (("gemma",gemma), ("qwen",qwen)):
            result[name+"_literal_only"] = metrics(rows,[anchored(data[r["case"]]) for r in rows])
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trials", type=Path, nargs="+")
    parser.add_argument("--phase1", type=Path)
    parser.add_argument("--atlas", type=Path, help="Exact Phase 1 fixtures for the literal-label diagnostic")
    args = parser.parse_args()
    if args.atlas and not args.phase1:
        parser.error("--atlas requires --phase1")
    if len({p.stem for p in args.trials}) != len(args.trials):
        parser.error("Supply distinct trial names to avoid overwriting a result")
    results = {p.stem:report(p) for p in args.trials}
    if args.phase1:
        results["phase1"] = recorded_handoff(args.phase1, args.atlas)
    print(json.dumps(results, indent=2))
