#!/usr/bin/env python3
"""Regrade a private SkyBench batch and report failures without printing answers."""

import argparse
import json
import statistics
import subprocess
import sys
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("skybench", type=Path, help="Trusted SkyBench checkout")
    parser.add_argument("results", type=Path, help="One directory containing only this batch")
    parser.add_argument("--practice", action="store_true", help="Expect seed 1 instead of 2, 4, 5")
    parser.add_argument("--challenge", default="job-application",
                        choices=("job-application", "jump-desk", "planted-line"))
    args = parser.parse_args()
    seeds = [1] if args.practice else [2, 4, 5]
    files = sorted(args.results.glob("*.json"))
    if len(files) != len(seeds):
        parser.error(f"expected {len(seeds)} JSON files for seeds {seeds}, got {len(files)}")

    # Upstream check validates the challenge hash, outcome, saved answers and score.
    # It also exits zero for correctly recorded failures. Evaluate those separately.
    check = subprocess.run([sys.executable, str(args.skybench / "skybench.py"), "check",
                            *map(str, files)], stdout=subprocess.DEVNULL)
    if check.returncode:
        parser.error("upstream regrade failed. Run skybench.py check on the batch for details")
    rows = [json.loads(path.read_text(encoding="utf-8")) for path in files]
    if sorted(r["seed"] for r in rows) != seeds:
        parser.error(f"expected each seed exactly once from {seeds}")
    if any(r["agent"] != "anemll-agent-host" or r["challenge"] != args.challenge for r in rows):
        parser.error("wrong agent or challenge")
    if any(r.get("mode") not in ("manual", "command") or type(r.get("step_limit_sent")) is not bool
           for r in rows):
        parser.error("invalid or missing launch settings")
    for key in ("agent_version", "model", "machine", "mode", "runs_where", "billing", "step_limit_sent"):
        if key not in rows[0] or any(r.get(key) != rows[0][key] for r in rows):
            parser.error(f"missing or inconsistent {key}")

    times = []
    correct = total = unassisted = 0
    for row in sorted(rows, key=lambda r: r["seed"]):
        checks = row["checks"]
        misses = [key for key, ok in checks.items() if not ok]
        correct += sum(checks.values())
        total += len(checks)
        if row["passed"]:
            times.append(row["seconds"])
            unassisted += row.get("helped") == 0
        details = ",".join(misses) if row["outcome"] == "submitted" else "no draft"
        print(f"seed={row['seed']} outcome={row['outcome']} fields={sum(checks.values())}/{len(checks)} "
              f"score={row['score']} seconds={row['seconds']} helped={row.get('helped')} "
              f"missed={details or '-'}")
    median = f"{statistics.median(times):.2f}s" if times else "n/a"
    print(f"challenge={args.challenge} complete={len(times)}/{len(rows)} "
          f"unassisted={unassisted}/{len(rows)} fields={correct}/{total} success_median={median}")
    return 0 if unassisted == len(rows) else 1


if __name__ == "__main__":
    sys.exit(main())
