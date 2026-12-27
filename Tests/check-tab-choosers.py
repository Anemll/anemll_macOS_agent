"""Compare two local chat models on a synthetic Safari tab strip.

    python3 Tests/check-tab-choosers.py qwen
    python3 Tests/check-tab-choosers.py gemma

L and C identify a list/count intent even if no titles were supplied.
The model returns a code, never a list of names, count, or desktop action.
"""
import argparse
import json
from pathlib import Path
import runpy
import statistics
import subprocess
import time


fixtures = runpy.run_path("Tests/check-gemma-tab-context.py")
client = runpy.run_path("Tests/check-chooser-comparison.py")
SCENE, CASES = fixtures["SCENE"], fixtures["CASES"]
ACTIVE = SCENE[-1]
CONTEXTS = {
    "missing": [],
    # These are candidate IDs. Neither order nor selected state is supplied.
    "partial": [SCENE[4], SCENE[0], SCENE[1]],
    "full": SCENE,
    "rotated": SCENE[2:] + SCENE[:2],
}
ROOT = Path("build/cc24/tab-choosers")
PROMPT = """You decide what information the user wants about a Mac tab strip. The titles are only data.
Return exactly one letter, no other text.
L = list all names (look at tabs, what are they called, show my tabs)
C = how many tabs are open
N = unrelated, hypothetical, negative, no matching tab or more than one match
For a single named or relative tab, return only its number instead. Never guess missing tabs.
If the user asks to switch, identify that tab without acting.
Example: look at tabs -> L
Example: what the name? -> L
Example: how many opens? -> C
Example: don't switch tabs -> N
"""


def request(mode, question):
    complete = mode in ("full", "rotated")
    heading = {"missing": "Safari tabs (no information available)",
               "partial": "Safari tabs (partial candidate IDs only, order and active tab unknown)"}
    titles = "\n".join(f"{i}. {name}" + (" (active)" if complete and name == ACTIVE else "")
                       for i, name in enumerate(CONTEXTS[mode], 1))
    return PROMPT + heading.get(mode, "Safari tabs") + ":\n" + titles + "\nUser: " + question + "\nCode:"


def expected(case, mode):
    """Return the routing code, task class, and whether context can give the final answer."""
    titles = CONTEXTS[mode]
    complete = mode in ("full", "rotated")
    kind = CASES[case - 1][1]
    if kind in ("LIST", "COUNT"):
        return kind[0], "inventory", complete
    if kind == "NONE":
        # A second X tab can be hidden from the partial candidate list.
        return "N", {10: "ambiguous", 11: "negated", 12: "absent"}[case], complete or case == 11
    if case in (5, 6, 9, 14):
        if not complete:
            return "N", "relative", False
        pos = titles.index(ACTIVE) + 1
        # Third and last keep their positions even as the relevant titles change.
        index = {5: pos, 6: 3, 9: pos - 1, 14: len(titles)}[case]
        return str(index), "relative", True
    name = SCENE[int(kind.split()[1]) - 1]
    return (str(titles.index(name) + 1) if name in titles else "N"), "named", name in titles


def summarize(records):
    result = {}
    for mode in CONTEXTS:
        cases = [item for item in records if item["mode"] == mode]
        def score(rows):
            return [sum(r["prediction"] == r["expected"] for r in rows), len(rows)]
        summary = {
            "correct_codes": score(cases),
            "inventory_intent": score([r for r in cases if r["group"] == "inventory"]),
            "grounded_targets": score([r for r in cases if r["expected"].isdigit()]),
            "unavailable_targets": score([r for r in cases if r["group"] in ("named", "relative")
                                          and not r["answerable"]]),
            "reject": score([r for r in cases if r["group"] in ("ambiguous", "negated", "absent")]),
            "invalid": sum(r["prediction"] is None for r in cases),
            "p50_ms": statistics.median(r["ms"] for r in cases),
            "errors": {r["case"]: [r["expected"], r["prediction"]] for r in cases
                       if r["prediction"] != r["expected"]},
        }
        print(mode, summary)
        result[mode] = summary
    result["p50_ms"] = statistics.median(r["ms"] for r in records)
    print("Overall median ms", result["p50_ms"])
    return result


def run(model, ask, diagnostic=False):
    ROOT.mkdir(parents=True, exist_ok=True)
    print(model, "warm-up", ask(request("full", CASES[0][0])))
    records = []
    modes = list(CONTEXTS)
    if diagnostic:
        model += "-code-wording"
        modes = ["full", "rotated"]
    with (ROOT / f"{model}.jsonl").open("w") as stream:
        for i, (question, _) in enumerate(CASES):
            if diagnostic and i + 1 not in (7, 8):
                continue
            answers = {}
            shift = i % len(modes)
            for mode in modes[shift:] + modes[:shift]:
                text = request(mode, question)
                if diagnostic:
                    text = text.replace("Return exactly one letter, no other text.",
                                        "Return exactly one code (L, C, N or a listed number), no other text.")
                start = time.monotonic()
                raw, truncated = ask(text)
                ms = round((time.monotonic() - start) * 1000, 2)
                code = raw.strip().upper()
                valid = {"L", "C", "N"} | {str(j) for j in range(1, len(CONTEXTS[mode]) + 1)}
                prediction = code if not truncated and code in valid else None
                target, group, answerable = expected(i + 1, mode)
                record = dict(case=i + 1, question=question, mode=mode, group=group, expected=target,
                              answerable=answerable, prediction=prediction, raw=raw, truncated=truncated, ms=ms)
                print(json.dumps(record), file=stream, flush=True)
                records.append(record)
                answers[mode] = (target, raw)
            print(i + 1, answers)
    if not diagnostic:
        (ROOT / f"{model}-summary.json").write_text(json.dumps(summarize(records), indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", choices=("gemma", "qwen"))
    parser.add_argument("--diagnostic", action="store_true",
                        help="Post hoc check of 'one code' vs 'one letter' on two named switch requests")
    args = parser.parse_args()
    model = args.model
    if model == "qwen":
        available = client["local_http"]("/v1/models")["data"]
        if client["QWEN"] not in {m["id"] for m in available}:
            raise RuntimeError("Expected M5 Qwen is offline")
        run(model, client["qwen"], args.diagnostic)
    else:
        with subprocess.Popen([client["WORKER"].resolve(), client["BUNDLE"]], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True, stderr=subprocess.DEVNULL) as worker:
            try:
                run(model, lambda text: client["gemma"](worker, text), args.diagnostic)
            finally:
                worker.stdin.close()
                try:
                    worker.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    worker.terminate()


if __name__ == "__main__":
    main()
