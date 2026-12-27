"""Replay synthetic shortlists from check-embedding-labels.py against AgentGemma.
Pass a path to the benchmark's stdout, a signed AgentGemma and an E2B folder.
"""
import ast
import json
import pathlib
import statistics
import subprocess
import sys
import time

log, worker, bundle = sys.argv[1:]
source = pathlib.Path(__file__).with_name("check-embedding-labels.py")
cases = next(ast.literal_eval(s.value) for s in ast.parse(source.read_text()).body
             if isinstance(s, ast.Assign) and getattr(s.targets[0], "id", "") == "CASES")
rows = {}
for line in pathlib.Path(log).read_text().splitlines():
    if " -> " in line:
        title, data = line[3:].strip().split(" -> ")
        rows[title] = ast.literal_eval(data[:data.rindex("]") + 1])
assert len(rows) == len(cases)
with subprocess.Popen([worker, bundle], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as p:
    def select(q, labels, thinking):
        request = dict(question=q, choices=labels, thinking=thinking)
        start = time.monotonic()
        p.stdin.write(json.dumps(request) + "\n")
        p.stdin.flush()
        value = json.loads(p.stdout.readline())
        assert value in ("0", "1", "2", "3"), "Worker must return a single index"
        return (labels[int(value)-1] if value != "0" else None), round(1000*(time.monotonic()-start))
    select("warm", ["unused"], False)
    for thinking in (False, True):
        hits = abstain = rejected = 0
        costs = []
        for text, expected in cases:
            labels = rows[text]
            choice, elapsed = select(text, labels, thinking)
            costs.append(elapsed)
            if not expected or text.startswith(("don't", "do not")):
                rejected += choice is None
            else:
                hits += choice in expected
                abstain += choice is None
            print(thinking, text, "->", choice, elapsed, flush=True)
        print("thinking", thinking, "hits/30", hits, "abstentions/30", abstain,
              "rejected/5", rejected, "median ms", statistics.median(costs), flush=True)
    p.stdin.close()
    p.wait(timeout=20)
