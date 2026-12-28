#!/usr/bin/env python3
"""Prepare an offline V4 training ablation using the original private Colab bundle.

Never modifies an existing dataset. The only data inputs are train and dev500.
Use the same tokenizer, option order and chat template as the LoRA trainer.
"""
import argparse
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import random
import runpy
import sys


INPUTS = {
    "train": "5918174ba7e42f2d17c295f923bac62f6dc585287374104f6700d011edd313c5",
    "dev500": "c120c12d84568f86fcef2624f1afad84567bc904e8548428fcb82845f849441d",
}
NONE = "No listed control fits, or the user asked not to act"
QUESTION = "Which control does the user mean?"
audit = runpy.run_path(str(Path(__file__).with_name("check-jeff-coverage.py")))["audit"]


def require(condition, message):
    if not condition:
        raise ValueError(message)


def read_rows(folder, split):
    data = (folder / (split + ".jsonl")).read_bytes()
    require(hashlib.sha256(data).hexdigest() == INPUTS[split], f"Unexpected {split} data")
    rows = [json.loads(line) for line in data.splitlines()]
    audit(rows, 5)
    for row in rows:
        require(list(row["state"]) == ["window", "env", "request"] and
                row["instructions"] == QUESTION and row["options"]["none"] == NONE,
                f"Incompatible {split} prompt")
    return [r for r in rows if r["meta"]["case"] != "session"]


def state(row):
    return tuple(" ".join(s.casefold().split()) for s in row["state"].values())


def bare(text):
    return text.split(" · ")[0].rsplit(" (", 1)[0].strip().casefold()


def remake(row, controls, index, kind):
    options = {f"c{i+1}": s for i, s in enumerate(controls)}
    options["none"] = NONE
    return {**row, "options": options, "label": "none" if index is None else f"c{index+1}",
            "meta": {**row["meta"], "case": kind, "derived": True}}


def build(rows, length, is_dev):
    rng = random.Random(1 if is_dev else 0)
    rng.shuffle(rows)
    groups = defaultdict(list)
    seen = {}
    skipped = Counter()
    lengths = {}

    def key(row):
        # Identify the same decision even under an option permutation.
        return state(row), tuple(sorted(list(row["options"].values())[:-1]))

    def valid(row):
        k = key(row)
        if k in seen:
            require(seen[k] == row["options"][row["label"]], "Conflicting labels")
            skipped["duplicate"] += 1
            return False
        values = list(row["options"].values())[:-1]
        if len(set(values)) != len(values) or any(len(v.encode()) > 240 for v in values):
            skipped["invalid_options"] += 1
            return False
        n = length(row)
        if n > 256 or len(row["state"]["request"].encode()) > 512:
            skipped["too_long"] += 1
            return False
        lengths[k] = n
        return True

    def add(row):
        seen[key(row)] = row["options"][row["label"]]
        groups[len(row["options"])-1, row["label"] != "none"].append(row)

    sources = []
    for row in rows:
        width = len(row["options"]) - 1
        if width >= 3 and valid(row):
            add(row)
        if row["meta"]["case"] != "present" or row["meta"].get("dup") or width < 3:
            continue
        values = list(row["options"].values())[:-1]
        names = [bare(v) for v in values]
        if all(names) and len(set(names)) == width:
            sources.append(row)

    # A narrow positive has a corresponding negative of identical width.
    # Change just the target slot. Never fabricate an option or change the request.
    # A source is used for at most one narrow pair. Wider originals may be retained.
    for width, count in [(2, 60 if is_dev else 1500), (1, 50 if is_dev else 900)]:
        while sources and len(groups[width, True]) < count:
            row = sources.pop()
            target = row["options"][row["label"]]
            other = [s for k, s in row["options"].items() if k not in ("none", row["label"])]
            negative = rng.sample(other, width)
            slot = len(groups[width, True]) % width
            positive = negative.copy()
            positive[slot] = target
            p = remake(row, positive, slot, "present")
            n = remake(row, negative, None, "missing")
            if valid(p) and valid(n):
                add(p)
                add(n)
        require(len(groups[width, True]) == count, f"Insufficient pairs at width {width}")

    # Sample without replacement. Keep the original wide rows and label order.
    # Stratify by target position so option order cannot reveal the answer.
    result = []
    for width in range(1, 6):
        negatives = groups[width, False]
        by_slot = [list(filter(lambda r: r["label"] == f"c{i+1}", groups[width, True]))
                   for i in range(width)]
        per_slot = min(len(negatives) // width, *(len(slot) for slot in by_slot))
        require(per_slot > 0, f"Empty target position at width {width}")
        for slot in by_slot:
            result.extend(slot[:per_slot])
        result.extend(negatives[:width * per_slot])
    rng.shuffle(result)
    report = audit(result, 5)
    for entry in report.values():
        require(entry["covered"] and entry["present"] == entry["none"] and
                len(set(entry["by_slot"])) == 1, "Unbalanced output")
    return result, dict(total=len(result), by_width=report, skipped=dict(skipped),
                        max_tokens=max(lengths[key(r)] for r in result),
                        cases=dict(Counter(r["meta"]["case"] for r in result)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("source", "model", "repo", "output"):
        parser.add_argument("--" + arg, type=Path, required=True)
    args = parser.parse_args()
    if args.output.exists():
        raise FileExistsError("Select a fresh directory for balanced rows")
    sys.path.insert(0, str(args.repo / "coreai"))
    from jeff_coreai import load_decision_config, prompt_ids
    from jeff_snake import as_decision
    from transformers import AutoTokenizer
    config = load_decision_config(args.model)
    require(config["prompt_layout"] == "live-last", "Wrong prompt layout")
    tokenizer = AutoTokenizer.from_pretrained(str(args.model), local_files_only=True)

    def length(row):
        return len(prompt_ids(args.model, as_decision(row)[0], config, tokenizer))

    train, dev = [read_rows(args.source, split) for split in INPUTS]
    screens = lambda rows: {r["meta"].get("screen") for r in rows} - {None}
    require(not screens(train) & screens(dev), "Overlapping source scenes")
    held = {state(r) for r in dev}
    clean = [r for r in train if state(r) not in held]
    report = dict(input_sha256=INPUTS, removed_overlap=len(train)-len(clean))
    blobs = {}
    for name, rows in [("train", clean), ("dev", dev)]:
        output, stats = build(rows, length, name == "dev")
        blobs[name] = "".join(json.dumps(r, ensure_ascii=False) + "\n" for r in output).encode()
        stats["sha256"] = hashlib.sha256(blobs[name]).hexdigest()
        report[name] = stats
        print(name, json.dumps(stats), flush=True)
    args.output.mkdir(parents=True)
    for name, data in blobs.items():
        (args.output / (name + ".jsonl")).write_bytes(data)
    (args.output / "coverage.json").write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()
