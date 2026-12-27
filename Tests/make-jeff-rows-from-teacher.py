#!/usr/bin/env python3
"""Build Jeff training rows from teacher-verified requests on real windows.

    python3 Tests/make-jeff-rows-from-teacher.py OUT_DIR TEACHER.jsonl [MORE.jsonl ...] [--lexicon Tests/jeff-icon-lexicon.json]

Teacher files come from make-jeff-teacher-rows.py and make-jeff-extra-screens.py icons.
The lexicon adds hand-written icon, app and logo descriptions.

Writes train.jsonl, dev.jsonl and final.jsonl. Whole window titles are held
out: no title in final or dev appears in train. Same row format and the same
"none" option as Tests/make-jeff-rows.py.
"""
import argparse, hashlib, json, random, re
from pathlib import Path

NONE = "none"
FIXED = {NONE: "No listed control fits, or the user asked not to act"}
INSTRUCTIONS = "Which control does the user mean?"
NEGATE = ["don't {}", "do not {}", "wait, don't {}", "actually, never mind, do not {}", "no, don't {}", "please don't {}"]
VERBS = {"go", "open", "show", "hit", "turn", "start", "stop", "add", "remove", "delete", "save", "close", "run", "pick",
         "select", "choose", "share", "send", "make", "create", "clear", "reset", "hide", "unhide", "enable", "disable",
         "switch", "toggle", "export", "import", "apply", "cancel", "edit", "play", "pause", "search", "find", "mark",
         "copy", "print", "sync", "refresh", "reload", "expand", "collapse", "sort", "filter", "mute", "press", "click",
         "tap", "split", "undo", "redo", "set", "change", "launch", "bring", "take", "give", "put", "move", "view"}
UNRELATED = ["what's the weather tomorrow", "tell me a joke", "how tall is mount everest", "what time is it in tokyo",
             "who won the game last night", "how do you spell necessary", "what is seven times eight",
             "remind me why the sky is blue", "is it going to rain later", "how far is the moon",
             "what day is it today", "translate hello into french", "how many ounces in a pound",
             "who wrote war and peace", "what's the capital of australia", "how old is the universe",
             "define serendipity", "what should I have for lunch", "how long do cats live", "sing me a song",
             "what's a good name for a dog", "how do airplanes stay up", "when is the next full moon",
             "what's the square root of two", "tell me something interesting", "how many days until friday",
             "are you there", "never mind", "what was I saying", "hmm let me think"]


# The host names kinds its own way (JeffShadow.kind). Training rows must use the same words.
HOST_KIND = {"radio button": "button", "menu button": "button", "disclosure": "button", "pop-up": "menu", "combo box": "field"}
STOP = {"the", "and", "for", "you", "that", "this", "with", "not", "are", "was", "can", "open", "show", "what", "have", "from"}


def words(text):
    return {w for w in re.findall(r"[a-z0-9]{3,}", text.lower()) if w not in STOP}


def chatter(lines, pools, out, rng, split, count, case):
    """Speech that is not a request for any listed control: the answer is always none."""
    made = 0
    for _ in range(count * 6):
        if made >= count or not lines or not pools[split]:
            break
        text = rng.choice(lines)
        window, controls = rng.choice(pools[split])
        shown = rng.sample(controls, min(rng.choice([3, 3, 3, 5]), len(controls)))
        said = words(text)
        if any(said & words(c["label"]) for c in shown):
            continue                                  # the remark could be about one of these; skip
        out[split].append(make(window, shown, text, None, {"case": case}))
        made += 1


def bucket(title, screen):
    key = title.lower() if title else f"screen-{screen}"
    value = int(hashlib.sha256(key.encode()).hexdigest()[:8], 16) % 100
    return "final" if value < 12 else "dev" if value < 20 else "train"


def grams(text):
    text = re.sub(r"\W+", " ", text.lower())
    return {text[i:i + 3] for i in range(max(1, len(text) - 2))}


def similar(a, b):
    x, y = grams(a), grams(b)
    return len(x & y) / max(1, len(x | y))


def make(window, shown, request, target, meta):
    options = {f"c{i + 1}": f"{c['label']} ({c['kind']})" for i, c in enumerate(shown)}
    options.update(FIXED)
    key = NONE if target is None else f"c{[c['label'] for c in shown].index(target) + 1}"
    return {"state": {"window": window, "request": request}, "options": options,
            "instructions": INSTRUCTIONS, "label": key, "meta": meta}


def lexicon(data, pools, out, rng):
    """Icon, app and logo descriptions. The last phrasing of each entry is kept for the final split only."""
    phrase_owner = {}
    for group in ("controls", "logos"):
        for label, phrases in data[group].items():
            for phrase in phrases:
                phrase_owner.setdefault(phrase, set()).add(label)

    def emit(split, window, shown, request, target, case, copies):
        for _ in range(copies):
            listed = shown[:]
            rng.shuffle(listed)
            out[split].append(make(window, listed, request, target, {"case": case, "target": target, "style": "lexicon"}))

    apps = {**data["apps"], **data["apps_hold"]}
    names = list(apps)
    for name, phrases in apps.items():
        held = name in data["apps_hold"]
        for n, phrase in enumerate(phrases):
            split = "final" if held or (len(phrases) > 1 and n == len(phrases) - 1) else "train"
            for _ in range(2 if split == "final" else 5):
                others = rng.sample([x for x in names if x != name], rng.choice([2, 4, 7, 9]))
                shown = [{"label": x, "kind": "app"} for x in others + [name]]
                request = rng.choice(["{}", "open {}", "switch to {}", "bring up {}", "go to {}"]).format(phrase)
                if rng.random() < 0.85:
                    emit(split, "Desktop", shown, request, name, "app", 1)
                else:
                    emit(split, "Desktop", [c for c in shown if c["label"] != name], request, None, "app-missing", 1)
    for group, kind in (("controls", "button"), ("logos", "button")):
        for label, phrases in data[group].items():
            for n, phrase in enumerate(phrases):
                split = "final" if len(phrases) > 1 and n == len(phrases) - 1 else "train"
                if not pools[split]:
                    continue
                rivals = phrase_owner[phrase]
                for _ in range(2 if split == "final" else 6):
                    window, controls = rng.choice(pools[split])
                    # Never show two controls that the same picture could mean.
                    safe = [c for c in controls if c["label"] not in rivals and c["label"].lower() != label.lower()]
                    if len(safe) < 2:
                        continue
                    shown = rng.sample(safe, min(rng.choice([2, 4, 7, 9]), len(safe))) + [{"label": label, "kind": kind}]
                    emit(split, window, shown, phrase, label, group[:-1] + "-icon", 1)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("out", type=Path); p.add_argument("teacher", nargs="+")
    p.add_argument("--lexicon", type=Path)
    p.add_argument("--variants", type=int, default=1, help="distractor sets per request in train")
    p.add_argument("--host", action="store_true", help="host kind names, mostly 3 options, more 'none' rows")
    p.add_argument("--chatter", type=Path, help="JSON {kind: [lines]} from make-jeff-extra-screens.py chatter")
    p.add_argument("--extra-none", type=Path, help="JSON list of real utterances to use as 'none' rows in train only")
    p.add_argument("--max-train", type=int, default=0)
    p.add_argument("--seed", type=int, default=0)
    a = p.parse_args()
    rng = random.Random(a.seed)
    out = {"train": [], "dev": [], "final": []}
    pools = {"train": [], "dev": [], "final": []}          # real control lists, reused as distractors for lexicon rows
    for line in (l for path in a.teacher for l in open(path)):
        record = json.loads(line)
        if a.host:
            for c in record["controls"]:
                c["kind"] = HOST_KIND.get(c["kind"], c["kind"])
        controls = [c for c in record["controls"] if len(c["label"]) <= 40]
        labels = [c["label"] for c in controls]
        split = bucket(record["window"], record["screen"])
        if len(controls) >= 4:
            pools[split].append((record["window"], controls))
        for item in record.get("items", []):
            target = record["controls"][item["target"]]["label"]
            if not item["verified"] or target not in labels or len(controls) < 4:
                continue
            request = item["request"].strip().rstrip(".")
            others = [c for c in controls if c["label"] != target]
            synthetic_app = record["screen"] <= -1000
            for _ in range((a.variants + synthetic_app) if split == "train" else 1):
                size = min(rng.choice([3, 3, 3, 5, 8, 10] if a.host else [3, 5, 8, 10]), len(controls))
                # Hard distractors first: labels that look like the target or the request.
                ranked = sorted(others, key=lambda c: -(similar(c["label"], target) + similar(c["label"], request)))
                hard = ranked[:(size - 1 + 1) // 2]
                rest = [c for c in others if c not in hard]
                rng.shuffle(rest)
                shown = hard + rest[:size - 1 - len(hard)] + [next(c for c in controls if c["label"] == target)]
                rng.shuffle(shown)
                meta = {"screen": record["screen"], "style": item["style"], "target": target}
                case = rng.random()
                first = request.split()[0].lower() if request.split() else ""
                present, missing = (0.56, 0.90) if a.host else (0.72, 0.86)
                if case < present or (item["style"] == "icon" and case < 0.86):
                    out[split].append(make(record["window"], shown, request, target, {**meta, "case": "present"}))
                elif case < missing or first not in VERBS:
                    shown = [c for c in shown if c["label"] != target]
                    if len(shown) >= 2:
                        out[split].append(make(record["window"], shown, request, None, {**meta, "case": "missing"}))
                else:
                    text = rng.choice(NEGATE).format(request[0].lower() + request[1:])
                    out[split].append(make(record["window"], shown, text, None, {**meta, "case": "negated"}))
        if len(controls) >= 4 and rng.random() < 0.12:
            shown = rng.sample(controls, min(rng.choice([3, 5, 8]), len(controls)))
            pool = UNRELATED[:20] if split == "train" else UNRELATED[20:]      # unseen questions outside train
            out[split].append(make(record["window"], shown, rng.choice(pool), None,
                                   {"screen": record["screen"], "case": "unrelated"}))
    if a.lexicon:
        lexicon(json.loads(a.lexicon.read_text()), pools, out, rng)
    if a.chatter:
        kinds = json.loads(a.chatter.read_text())
        held = [l for lines in kinds.values() for l in lines[-max(1, len(lines) // 7):]]
        train = [l for lines in kinds.values() for l in lines[:-max(1, len(lines) // 7)]]
        chatter(train, pools, out, rng, "train", 2200, "chatter")
        chatter(held, pools, out, rng, "dev", 200, "chatter")
        chatter(held, pools, out, rng, "final", 300, "chatter")
    if a.extra_none:
        real = json.loads(a.extra_none.read_text())
        chatter(real, pools, out, rng, "train", 3 * len(real), "session")
    if a.max_train and len(out["train"]) > a.max_train:
        keep = [r for r in out["train"] if r["meta"]["case"] in ("chatter", "session") or r["meta"].get("screen", 0) <= -1000]
        rest = [r for r in out["train"] if r not in keep]
        rng.shuffle(rest)
        out["train"] = keep + rest[:max(0, a.max_train - len(keep))]
    a.out.mkdir(parents=True, exist_ok=True)
    for name, rows in out.items():
        rng.shuffle(rows)
        (a.out / f"{name}.jsonl").write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows))
        cases = {}
        for r in rows:
            cases[r["meta"]["case"]] = cases.get(r["meta"]["case"], 0) + 1
        print(f"{name}: {len(rows)} rows · {cases}")


if __name__ == "__main__":
    main()
