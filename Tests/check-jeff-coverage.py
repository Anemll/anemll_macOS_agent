#!/usr/bin/env python3
"""Audit Jeff JSONL files before training, one split at a time.

Usage: python3 Tests/check-jeff-coverage.py rows/{train,dev,final}.jsonl
Reports counts only. Exits 1 if a supported list size is absent, always
abstains, never abstains, or never uses a target position.
"""
import argparse
import collections
import json
from pathlib import Path


def audit(rows, max_controls):
    counts = collections.defaultdict(collections.Counter)
    for number, row in enumerate(rows, 1):
        options = row["options"]
        label = row["label"]
        width = len(options) - 1
        expected = [f"c{i+1}" for i in range(width)] + ["none"]
        if width < 1 or list(options) != expected or label not in options:
            raise ValueError(f"Invalid option order or label at row {number}")
        counts[width][label] += 1

    report = {}
    for width in sorted(set(range(1, max_controls+1)) | set(counts)):
        group = counts[width]
        slots = [group[f"c{i+1}"] for i in range(width)]
        report[width] = dict(present=sum(slots), none=group["none"], by_slot=slots,
                             covered=bool(group["none"] and all(slots)))
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("splits", nargs="+", type=Path)
    parser.add_argument("--max-controls", type=int, choices=range(1, 11), default=5)
    args = parser.parse_args()
    passed = True
    for path in args.splits:
        with path.open(encoding="utf-8") as stream:
            result = audit((json.loads(line) for line in stream), args.max_controls)
        print(json.dumps(dict(split=path.stem, counts=result)))
        passed &= all(row["covered"] for row in result.values())
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
