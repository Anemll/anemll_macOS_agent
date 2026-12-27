#!/usr/bin/env python3
"""Compare the native AgentJeff helper with the Python reference server on the same rows.

    python3 Tests/check-jeff-native.py WORKER ROWS.jsonl --model BASE_MODEL_DIR --build ADAPTER_COREAI_DIR
                                       [--url http://127.0.0.1:8798] [--adapter macos] [--limit 200]

Runs the helper alone and reports how many answers are right, and its latency. No server is needed.
With --url it also compares each pick with a running reference server.
"""
import argparse, importlib.util, json, os, statistics as st, subprocess, uuid
from pathlib import Path

spec = importlib.util.spec_from_file_location("c", Path(__file__).with_name("check-jeff-rows.py"))
ref = importlib.util.module_from_spec(spec); spec.loader.exec_module(ref)

p = argparse.ArgumentParser()
p.add_argument("worker"); p.add_argument("rows")
p.add_argument("--model", required=True); p.add_argument("--build", required=True)
p.add_argument("--url", default=None); p.add_argument("--adapter", default="macos")
p.add_argument("--limit", type=int, default=200)
a = p.parse_args()
rows = [json.loads(l) for l in open(a.rows)][:a.limit]
env = dict(os.environ, JEFF_MODEL=os.path.expanduser(a.model), JEFF_BUILD=os.path.expanduser(a.build))
w = subprocess.Popen([a.worker], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env)
assert w.stdout.readline().strip() == "READY"
same = 0; gap = []; ms = []; right = 0
for r in rows:
    options = [v for k, v in r["options"].items() if k != "none"]
    req = {"id": str(uuid.uuid4()), "window": r["state"]["window"], "request": r["state"]["request"], "options": options}
    if "env" in r["state"]:
        req["env"] = r["state"]["env"]
    w.stdin.write(json.dumps(req, ensure_ascii=False) + "\n"); w.stdin.flush()
    got = json.loads(w.stdout.readline())
    native = "none" if got["pick"] == 0 else f'c{got["pick"]}'
    ms.append(got["ms"]); right += native == r["label"]
    if a.url:  # optional: also compare with a running reference server
        choice, top, _, _ = ref.ask(a.url, r, a.adapter)
        same += native == choice; gap.append(abs(got["confidence"] - top))
w.stdin.close()
print(f"rows {len(rows)} · " + (f"same pick as reference {same} · largest confidence difference {max(gap):.4f} · " if a.url else "")
      + f"native right {right} · native ms median {st.median(ms):.1f} p95 {sorted(ms)[int(len(ms) * .95) - 1]:.1f}")
