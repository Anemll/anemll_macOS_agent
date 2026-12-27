"""Opt-in native test. Run python3 Tests/gemma-cancellation-soak.py PATH_TO_AgentGemma.

Sends only synthetic text to a single local CLI worker. No host app or
desktop session is needed. FORGE_E2B_BUNDLE overrides the model folder.
"""

import argparse
import json
import math
import os
from pathlib import Path
import random
import select
import subprocess
import time
import uuid


ROOT = Path(__file__).resolve().parents[1]
LONG = {"question": "List the first thirty positive multiples of 17 as decimal digits separated by commas."}
SHORT = [
    ("Which is the other tab?", "PAIR"),
    ("Which tabs are open in my other window?", "BACK LIST"),
    ("What tab is selected in the other window?", "BACK ACTIVE"),
]
SEED = 0xCC19
PERIOD = 2.1


def ask(worker, payload):
    key = str(uuid.uuid4()).upper()
    worker.stdin.write(f"{key} {json.dumps(payload)}\n".encode())
    worker.stdin.flush()
    return key


def cancel(worker, key):
    worker.stdin.write(f"{key}\n".encode())
    worker.stdin.flush()


def receive(worker, key, counts, timeout=15):
    # Only one response is due. Fail on extra, partial or misrouted frames.
    deadline = time.monotonic() + timeout
    frame = bytearray()
    while not frame.endswith(b"\n"):
        left = deadline - time.monotonic()
        if left <= 0 or not select.select([worker.stdout], [], [], left)[0]:
            raise TimeoutError("No completed reply from worker")
        chunk = os.read(worker.stdout.fileno(), 8192)
        if not chunk:
            raise EOFError("Worker exited without a complete reply")
        frame.extend(chunk)
        if len(frame) > 8192:
            raise ValueError("Oversized reply")
    actual, _, value = frame.decode().partition(" ")
    if actual != key or frame.count(b"\n") != 1:
        counts["bad_id_or_extra_frame"] += 1
        raise ValueError(f"Wrong reply ID or extra frame: {actual!r}")
    return json.loads(value)


def ms(start, end):
    return round(1000 * (end - start), 3)


def summary(records, counts, started):
    stats = {"trials": len(records), "elapsed_s": round(time.monotonic() - started, 1), **counts}
    for name in ("offset_ms", "cancel_ack_ms", "cancel_to_next_ms", "next_reply_ms"):
        samples = sorted(r[name] for r in records if r[name] is not None)
        if samples:
            stats[name] = {"n": len(samples), **{
                f"p{p}": samples[math.ceil(p * len(samples) / 100) - 1] for p in (50, 95, 99, 100)
            }}
    print(json.dumps(stats), flush=True)


def run(worker, trials, log, counts, records):
    def short(question):
        return ask(worker, {"question": question, "history": [], "desktop": True})

    for question, expected in SHORT:
        result = receive(worker, short(question), counts, timeout=180)
        if result != expected:
            raise ValueError(f"Warm-up expected {expected!r}, got {result!r}")
    start = time.monotonic()
    full = receive(worker, ask(worker, LONG), counts)
    if not isinstance(full, str) or len(full) < 20 or full.startswith("ERROR"):
        raise ValueError(f"Full generation failed: {full!r}")
    meta = {"seed": SEED, "period_s": PERIOD, "baseline_ms": ms(start, time.monotonic())}
    print(json.dumps(meta), file=log, flush=True)
    print(json.dumps(meta), flush=True)
    rng = random.Random(SEED)
    started = time.monotonic()
    for i in range(trials):
        delay = rng.randint(120, 620)
        question, expected = SHORT[i % len(SHORT)]
        start = time.monotonic()
        old = ask(worker, LONG)
        time.sleep(max(0, delay / 1000 - (time.monotonic() - start)))
        ready = bool(select.select([worker.stdout], [], [], 0)[0])
        stop = time.monotonic()
        cancel(worker, old)
        prior = receive(worker, old, counts)
        ack = time.monotonic()
        current = short(question)
        cancel(worker, old)  # A stale cancel must leave the new request intact.
        result = receive(worker, current, counts)
        end = time.monotonic()
        if prior is not None:
            counts["early_completion" if ready else "late_completion"] += 1
            if prior != full:
                counts["different_from_full"] += 1
        if result != expected:
            counts["bad_next"] += 1
        record = {
            "trial": i + 1, "delay_ms": delay, "offset_ms": ms(start, stop),
            "ready_before_cancel": ready, "cancelled": prior is None, "expected": expected,
            "correct": result == expected, "cancel_ack_ms": ms(stop, ack) if prior is None else None,
            "cancel_to_next_ms": ms(stop, end) if result == expected else None,
            "next_reply_ms": ms(ack, end) if result == expected else None,
        }
        records.append(record)
        print(json.dumps(record), file=log, flush=True)
        if len(records) % 100 == 0 or len(records) == trials:
            summary(records, counts, started)
        if len(records) < trials:
            time.sleep(max(1, PERIOD - (time.monotonic() - start)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("worker", type=Path)
    parser.add_argument("--trials", type=int, default=300)
    args = parser.parse_args()
    if args.trials < 1:
        parser.error("Expected a positive number of trials")
    current = Path.home() / "Library/Application Support/AnemllAgentHost/ForgeE2B"
    legacy = ROOT.parent / "CoreAI-LiteRT/standalone/bundle"
    bundle = Path(os.getenv("FORGE_E2B_BUNDLE", current if current.is_dir() else legacy)).expanduser()
    env = {k: os.environ[k] for k in ("HOME", "TMPDIR", "MPSGRAPH_ANE_BONDED_COMPILE_MODE") if k in os.environ}
    path = ROOT / "build" / f"gemma-cancellation-{time.time_ns()}.jsonl"
    path.parent.mkdir(exist_ok=True)
    print("Timing log:", path, flush=True)
    counts = dict(early_completion=0, late_completion=0, different_from_full=0,
                  bad_id_or_extra_frame=0, bad_next=0, failures=0)
    records = []
    start = time.monotonic()
    with path.open("x") as log, subprocess.Popen(
        [args.worker.resolve(), bundle, "--requests-v1"], env=env, stdin=subprocess.PIPE,
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    ) as worker:
        try:
            run(worker, args.trials, log, counts, records)
            worker.stdin.close()
            if worker.wait(timeout=15) != 0 or worker.stdout.read(1):
                raise ValueError("Worker failed to exit cleanly or emitted an extra frame")
        except BaseException:
            counts["failures"] += 1
            summary(records, counts, start)
            worker.kill()
            raise
    return int(any(counts.values()))


if __name__ == "__main__":
    raise SystemExit(main())
