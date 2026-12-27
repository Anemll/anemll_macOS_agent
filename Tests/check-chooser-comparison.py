"""Read-only target choice with native Gemma's general question mode or local Qwen.

python3 Tests/make-jeff-rows.py build/cc24/chooser --seed 0
python3 Tests/check-chooser-comparison.py qwen
python3 Tests/check-chooser-comparison.py gemma
python3 Tests/check-chooser-comparison.py gemma --explicit-abstention

The worker's dedicated choices interface accepts at most three candidate labels.
Use the same user prompt for both general chat models and no per-row history.
"""
import argparse
import http.client
import json
import os
from pathlib import Path
import re
import select
import statistics
import subprocess
import time

ROOT = Path("build/cc24/chooser")
WORKER = Path("build/cc22/Build/Products/Debug/AnemllAgentHost.app/Contents/Helpers/AgentGemma")
BUNDLE = Path.home() / "Library/Application Support/AnemllAgentHost/ForgeE2B"
QWEN = "qwen4-35b-a3b-m5"


def prompt(row, explicit_abstention=False):
    state = row["state"]
    options = "\n".join(f"{key}: {value}" for key, value in row["options"].items())
    extra = ("First check if the request is negated or canceled. If so, return none. "
             "Also return none if the intended control is missing, ambiguous or unrelated. "
             "Do not substitute a similar or opposite control. " if explicit_abstention else "")
    return (row["instructions"] + "\nReturn only one listed key (e.g. c1 or none). "
            "Match the intended meaning, even when the wording differs. " + extra +
            "This is a classification task. Do not act.\n"
            f"App: {state['app']}\nWindow: {state['window']}\n{options}\nRequest: {state['request']}")


def local_http(path, body=None):
    conn = http.client.HTTPConnection("127.0.0.1", 8081, timeout=20)
    try:
        conn.request("GET" if body is None else "POST", path,
                     None if body is None else json.dumps(body).encode(),
                     {"Content-Type": "application/json"})
        reply = conn.getresponse()
        if reply.status != 200:
            raise RuntimeError(f"Local Forge HTTP {reply.status}")
        return json.load(reply)
    finally:
        conn.close()


def qwen(text):
    data = local_http("/v1/chat/completions", {
        "model": QWEN, "temperature": 0, "max_tokens": 12, "stream": False,
        "chat_template_kwargs": {"enable_thinking": False},
        "messages": [{"role": "user", "content": text}],
    })
    choice = data["choices"][0]
    return choice["message"]["content"], choice["finish_reason"] == "length"


def gemma(worker, text):
    worker.stdin.write(json.dumps({"question": text}) + "\n")
    worker.stdin.flush()
    if not select.select([worker.stdout], [], [], 90)[0]:
        raise TimeoutError("Native worker timed out")
    answer = json.loads(worker.stdout.readline())
    if answer.startswith("ERROR:"):
        raise RuntimeError(answer)
    return answer, answer.endswith("…")


def evaluate(row, result, truncated):
    # Only a single whole key is actionable for strict evaluation. A loose
    # parse is diagnostic only, and refuses any response with competing keys.
    valid = row["options"]
    raw = result.strip().casefold()
    strict = raw if raw in valid and not truncated else None
    keys = set(re.findall(r"\b(?:c[0-9]+|none)\b", raw))
    loose = next(iter(keys)) if len(keys) == 1 and keys <= valid.keys() and not truncated else None
    return strict, loose


def summarize(records, rows):
    for field in ("strict", "loose"):
        wrong = correct = abstain = invalid = false_none = false_pick = 0
        for item in records:
            choice, wanted = item[field], item["label"]
            if choice is None:
                invalid += 1
            if choice in (None, "none"):
                abstain += 1
                false_none += wanted != "none"
            elif choice == wanted:
                correct += 1
            else:
                wrong += 1
                false_pick += wanted == "none"
        print(field, dict(correct=correct, wrong=wrong, abstain=abstain, invalid_within_abstain=invalid,
                          missed_target=false_none, picked_when_none=false_pick))
    times = sorted(record["ms"] for record in records)
    print("round trip ms", dict(median=statistics.median(times), p95=times[int(.95 * len(times))-1]))
    negated = [r for r in records if re.search(r"\b(?:don't|do not)\b", rows[r["i"]]["state"]["request"])]
    print("strict picks despite negation", sum(r["strict"] not in (None, "none") for r in negated),
          "of", len(negated))


def run(model, ask, explicit_abstention):
    rows = [json.loads(line) for line in (ROOT / "final.jsonl").read_text().splitlines()]
    assert len(rows) == 125 and sum(r["label"] == "none" for r in rows) == 32
    if explicit_abstention:
        model += "-explicit-abstention"
    print("warm-up", model, ask(prompt(rows[0], explicit_abstention)))
    records = []
    with (ROOT / f"{model}.jsonl").open("w") as f:
        for i, row in enumerate(rows):
            text = prompt(row, explicit_abstention)
            start = time.monotonic()
            raw, truncated = ask(text)
            ms = round((time.monotonic() - start) * 1000, 2)
            strict, loose = evaluate(row, raw, truncated)
            item = dict(i=i, label=row["label"], strict=strict, loose=loose, raw=raw, truncated=truncated, ms=ms)
            records.append(item)
            print(json.dumps(item), file=f, flush=True)
            if (i + 1) % 25 == 0:
                print(model, i + 1, round(statistics.median(r["ms"] for r in records)), "ms")
    summarize(records, rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", choices=("qwen", "gemma"))
    parser.add_argument("--explicit-abstention", action="store_true",
                        help="Exploratory prompt added after the initial comparison")
    args = parser.parse_args()
    if args.model == "qwen":
        if QWEN not in {model["id"] for model in local_http("/v1/models")["data"]}:
            raise RuntimeError("Expected local M5 35B model is unavailable")
        run("qwen", qwen, args.explicit_abstention)
    else:
        env = {k: os.environ[k] for k in ("HOME", "TMPDIR", "MPSGRAPH_ANE_BONDED_COMPILE_MODE") if k in os.environ}
        with subprocess.Popen([WORKER.resolve(), BUNDLE], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, text=True, env=env) as worker:
            try:
                run("gemma", lambda text: gemma(worker, text), args.explicit_abstention)
            finally:
                worker.stdin.close()
                try:
                    worker.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    worker.terminate()


if __name__ == "__main__":
    main()
