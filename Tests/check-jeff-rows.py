#!/usr/bin/env python3
"""Score Jeff on target-choice rows through a local System 1 server.

    python3 Tests/check-jeff-rows.py ROWS.jsonl [--url http://127.0.0.1:8796] [--adapter NAME]
                                                [--threshold 0.0] [--limit N] [--show 10]

Rows come from Tests/make-jeff-rows.py. The request is the same one the host
would send: POST /v1/systemone with a state and one choice question. Only the
loopback address is accepted, so no row can leave this Mac.
"""
import argparse, json, statistics as st, sys, time, urllib.request
from urllib.parse import urlparse


def ask(url, row, adapter):
    body = {"state": row["state"],
            "questions": {"target": {"type": "choice", "instructions": row["instructions"],
                                     "criteria": row["options"]}}}
    if adapter:
        body["adapter"] = adapter
    request = urllib.request.Request(url + "/v1/systemone", json.dumps(body).encode(),
                                     {"Content-Type": "application/json"})
    start = time.perf_counter()
    with urllib.request.urlopen(request, timeout=20) as reply:
        data = json.load(reply)
    wall = (time.perf_counter() - start) * 1e3
    answer = data["answers"]["target"]
    return answer["choice"], max(answer["probabilities"].values()), data["timings"]["total_ms"], wall


def main():
    p = argparse.ArgumentParser()
    p.add_argument("rows")
    p.add_argument("--url", default="http://127.0.0.1:8796")
    p.add_argument("--adapter")
    p.add_argument("--threshold", type=float, default=0.0, help="below this top probability, treat as abstain")
    p.add_argument("--limit", type=int, default=0)
    p.add_argument("--show", type=int, default=10, help="print this many wrong picks")
    a = p.parse_args()
    if urlparse(a.url).hostname not in ("127.0.0.1", "localhost", "::1"):
        sys.exit("Only a loopback server is allowed.")
    rows = [json.loads(line) for line in open(a.rows) if line.strip()]
    if a.limit:
        rows = rows[:a.limit]
    ask(a.url, rows[0], a.adapter)          # warm
    results = []
    for row in rows:
        choice, top, model_ms, wall = ask(a.url, row, a.adapter)
        results.append((row, choice, top, model_ms, wall))

    def tally(threshold):
        correct = wrong = abstain = false_none = 0
        for row, choice, top, _, _ in results:
            picked = "none" if top < threshold else choice
            want = row["label"]
            if picked == "none":
                abstain += 1
                false_none += want != "none"
            elif picked == want:
                correct += 1
            else:
                wrong += 1                     # acted on the wrong control, or acted when it should not
        return correct, wrong, abstain, false_none

    has_target = sum(r[0]["label"] != "none" for r in results)
    print(f"rows {len(results)} · with a target {has_target} · without {len(results) - has_target}")
    for threshold in sorted({a.threshold, 0.0, 0.5, 0.7, 0.9}):
        c, w, n, f = tally(threshold)
        print(f"threshold {threshold:.2f}: correct pick {c} · wrong pick {w} · abstained {n} "
              f"(of which {f} had a target)")
    model = [r[3] for r in results]
    wall = [r[4] for r in results]
    print(f"model ms median {st.median(model):.1f} p95 {sorted(model)[int(len(model) * .95) - 1]:.1f} · "
          f"round trip ms median {st.median(wall):.1f}")
    shown = 0
    for row, choice, top, _, _ in results:
        if choice != row["label"] and choice != "none" and shown < a.show:
            shown += 1
            print(f"  wrong: {row['state']['request']!r} -> {row['options'][choice]} ({top:.2f}), "
                  f"wanted {row['options'][row['label']]}")


if __name__ == "__main__":
    main()
