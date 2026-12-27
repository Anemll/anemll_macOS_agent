#!/usr/bin/env python3
"""Build Jeff version 4 rows: controls described with container, position, order and neighbours.

    python3 Tests/make-jeff-rows-v4.py OUT_DIR --structure S.jsonl --struct-teacher T.jsonl
        [--flat-teacher teacher.jsonl] [--synthetic teacher-web.jsonl teacher-apps.jsonl ...]
        [--chatter chatter.json] [--extra-none session.json] [--lexicon jeff-icon-lexicon.json]
        [--max-train 12000] [--seed 0]

Option text comes from Tests/jeff_format.py. At most 5 options plus "none".
Row: {"state": {"window", "env", "request"}, "options", "instructions", "label", "meta"}.
"env" is "readable", "readable · sheet open" or "not readable · remote screen".

Sources
- struct teacher: requests written against the structured description (repeated names, rows).
- flat teacher: earlier verified requests, reused where the name is unique in its window.
- synthetic: invented web and app screens. They have no geometry, so only kind-based parts are added.
- chatter, extra-none: speech that is not a request for a listed control. Always "none".
- lexicon: app descriptions, and a few remote-screen cases built from the app names.

Split: windows that share many control names are treated as one app and kept on one side.
"""
import argparse, hashlib, importlib.util, json, random, re, sys
from pathlib import Path

here = Path(__file__).parent
sys.path.insert(0, str(here))
import jeff_format
spec = importlib.util.spec_from_file_location("old", here / "make-jeff-rows-from-teacher.py")
old = importlib.util.module_from_spec(spec); spec.loader.exec_module(old)

NONE, FIXED, INSTRUCTIONS = old.NONE, old.FIXED, old.INSTRUCTIONS
SIZES = [3, 3, 4, 5]
POS = ["top left", "top", "top right", "left", "center", "right", "bottom left", "bottom", "bottom right"]


def clusters(screens):
    """Group windows that share at least 40% of their control names: a stand-in for 'same app'."""
    names = {k: {c["label"].lower() for c in v["controls"]} for k, v in screens.items()}
    keys = list(names)
    parent = {k: k for k in keys}

    def find(x):
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    index = {}
    for k in keys:
        for n in names[k]:
            index.setdefault(n, []).append(k)
    for k in keys:
        seen = {}
        for n in names[k]:
            for other in index[n]:
                if other > k:
                    seen[other] = seen.get(other, 0) + 1
        for other, shared in seen.items():
            if shared / len(names[k] | names[other]) >= 0.4:
                parent[find(other)] = find(k)
    return {k: find(k) for k in keys}


def bucket(key):
    value = int(hashlib.sha256(str(key).encode()).hexdigest()[:8], 16) % 100
    return "final" if value < 14 else "dev" if value < 22 else "train"


def row(window, env, described, request, target, meta):
    options = {f"c{i + 1}": text for i, text in enumerate(described)}
    options.update(FIXED)
    return {"state": {"window": window, "env": env, "request": request}, "options": options,
            "instructions": INSTRUCTIONS, "label": NONE if target is None else f"c{target + 1}", "meta": meta}


def pick(rng, controls, target, request):
    """Indexes to show: the target, every control sharing its name (up to 3), look-alikes, then others."""
    size = rng.choice(SIZES)
    name = controls[target]["label"].lower()
    twins = [i for i, c in enumerate(controls) if i != target and c["label"].lower() == name]
    rng.shuffle(twins)
    chosen = twins[:min(3, size - 1)]
    rest = [i for i in range(len(controls)) if i != target and i not in chosen]
    rest.sort(key=lambda i: -(old.similar(controls[i]["label"], controls[target]["label"]) + old.similar(controls[i]["label"], request)))
    hard = rest[:max(0, (size - 1 - len(chosen) + 1) // 2)]
    loose = [i for i in rest if i not in hard]
    rng.shuffle(loose)
    shown = chosen + hard + loose[:max(0, size - 1 - len(chosen) - len(hard))] + [target]
    rng.shuffle(shown)
    return shown


def emit(out, split, rng, window, env, controls, target, request, meta, describe):
    shown = pick(rng, controls, target, request)
    first = request.split()[0].lower() if request.split() else ""
    case = rng.random()
    if case < 0.66:
        out[split].append(row(window, env, [describe(controls, i) for i in shown], request, shown.index(target), {**meta, "case": "present"}))
    elif case < 0.94 or first not in old.VERBS:
        shown = [i for i in shown if i != target]          # same-named controls stay: "M6B is not there, M6 is"
        if len(shown) >= 2:
            out[split].append(row(window, env, [describe(controls, i) for i in shown], request, None, {**meta, "case": "missing"}))
    else:
        text = rng.choice(old.NEGATE).format(request[0].lower() + request[1:])
        out[split].append(row(window, env, [describe(controls, i) for i in shown], text, None, {**meta, "case": "negated"}))


def synthetic_describe(controls, index):
    """Invented screens have no geometry. Add only what the kind implies; the host may also omit parts."""
    c = controls[index]
    text = f'{c["label"]} ({c["kind"]})'
    if c["kind"] == "menu item":
        return text + " · menu bar"
    if c["kind"] == "tab":
        return text + " · tab group · top"
    if c["kind"] == "row":
        near = [controls[j]["label"][:24] for j in (index - 1, index + 1) if 0 <= j < len(controls) and controls[j]["kind"] == "row"]
        return text + " · list" + (" · near " + ", ".join(near) if near else "")
    return text


def main():
    p = argparse.ArgumentParser()
    p.add_argument("out", type=Path)
    p.add_argument("--structure", required=True); p.add_argument("--struct-teacher", required=True)
    p.add_argument("--flat-teacher"); p.add_argument("--synthetic", nargs="*", default=[])
    p.add_argument("--chatter", type=Path); p.add_argument("--extra-none", type=Path); p.add_argument("--lexicon", type=Path)
    p.add_argument("--max-train", type=int, default=0); p.add_argument("--seed", type=int, default=0)
    a = p.parse_args()
    rng = random.Random(a.seed)
    out = {"train": [], "dev": [], "final": []}
    pools = {"train": [], "dev": [], "final": []}

    screens = {}
    for line in open(a.structure):
        s = json.loads(line)
        screens[s["screen"]] = s
    group = clusters(screens)
    env_of = {k: "readable · sheet open" if any(st["role"] in ("sheet", "dialog") for c in s["controls"] for st in c["path"]) else "readable"
              for k, s in screens.items()}
    for k, s in screens.items():
        pools[bucket(group[k])].append((s["window"], env_of[k], s["controls"]))

    for line in open(a.struct_teacher):
        record = json.loads(line)
        s = screens[record["screen"]]
        split = bucket(group[record["screen"]])
        for item in record.get("items", []):
            if item["verified"]:
                emit(out, split, rng, s["window"], env_of[record["screen"]], s["controls"], item["target"],
                     item["request"].strip().rstrip("."), {"screen": record["screen"], "style": item["style"], "dup": item["dup"],
                                                            "source": "struct"}, jeff_format.describe)

    if a.flat_teacher:
        for line in open(a.flat_teacher):
            record = json.loads(line)
            s = screens.get(record["screen"])
            if not s:
                continue
            where = {}
            for i, c in enumerate(s["controls"]):
                where.setdefault(c["label"].lower(), []).append(i)
            split = bucket(group[record["screen"]])
            for item in record.get("items", []):
                hit = where.get(record["controls"][item["target"]]["label"].lower(), [])
                if item["verified"] and len(hit) == 1 and rng.random() < 0.6:
                    emit(out, split, rng, s["window"], env_of[record["screen"]], s["controls"], hit[0],
                         item["request"].strip().rstrip("."), {"screen": record["screen"], "style": item["style"], "dup": False,
                                                                "source": "flat"}, jeff_format.describe)

    for path in a.synthetic:
        for line in open(path):
            record = json.loads(line)
            for c in record["controls"]:
                c["kind"] = old.HOST_KIND.get(c["kind"], c["kind"])
            controls = [c for c in record["controls"] if len(c["label"]) <= 40]
            if len(controls) < 4:
                continue
            split = bucket("syn" + record["window"].lower())
            for item in record.get("items", []):
                label = record["controls"][item["target"]]["label"]
                hit = [i for i, c in enumerate(controls) if c["label"] == label]
                if item["verified"] and hit:
                    emit(out, split, rng, record["window"], "readable", controls, hit[0], item["request"].strip().rstrip("."),
                         {"screen": record["screen"], "style": item["style"], "dup": False, "source": "synthetic"}, synthetic_describe)

    def none_rows(lines, split, count, case):
        made = 0
        for _ in range(count * 6):
            if made >= count or not lines or not pools[split]:
                break
            text = rng.choice(lines)
            window, env, controls = rng.choice(pools[split])
            shown = rng.sample(range(len(controls)), min(rng.choice(SIZES), len(controls)))
            if any(old.words(text) & old.words(controls[i]["label"]) for i in shown):
                continue
            out[split].append(row(window, env, [jeff_format.describe(controls, i) for i in shown], text, None, {"case": case}))
            made += 1

    if a.chatter:
        kinds = json.loads(a.chatter.read_text())
        held = [l for lines in kinds.values() for l in lines[-max(1, len(lines) // 7):]]
        train = [l for lines in kinds.values() for l in lines[:-max(1, len(lines) // 7)]]
        none_rows(train, "train", 2000, "chatter"); none_rows(held, "dev", 200, "chatter"); none_rows(held, "final", 300, "chatter")
    if a.extra_none:
        real = json.loads(a.extra_none.read_text())
        none_rows(real, "train", 3 * len(real), "session")

    if a.lexicon:
        data = json.loads(a.lexicon.read_text())
        apps = {**data["apps"], **data["apps_hold"]}
        names = list(apps)
        for name, phrases in apps.items():
            held = name in data["apps_hold"]
            for n, phrase in enumerate(phrases):
                split = "final" if held or (len(phrases) > 1 and n == len(phrases) - 1) else "train"
                for _ in range(2 if split == "final" else 3):
                    others = rng.sample([x for x in names if x != name], rng.choice([2, 3, 4]))
                    listed = [f"{x} (app) · {rng.choice(['not in front', 'not in front', 'not running'])}" for x in others]
                    request = rng.choice(["{}", "open {}", "switch to {}", "bring up {}"]).format(phrase)
                    spot = rng.randrange(len(listed) + 1)
                    listed.insert(spot, f"{name} (app) · not in front")
                    out[split].append(row("Desktop", "readable", listed, request, spot, {"case": "app"}))
            # A remote or unreadable surface in front: the name on screen is what the user is looking at.
            split = "final" if held else "train"
            for _ in range(1 if held else 2):
                others = rng.sample([x for x in names if x != name], 2)
                seen = f"{name} (text) · remote screen · {rng.choice(POS)}"
                local = f"{name} (app) · not in front"
                listed = [seen, local] + [f"{o} (text) · remote screen · {rng.choice(POS)}" for o in others]
                rng.shuffle(listed)
                there = rng.random() < 0.6
                request = rng.choice(["click on {}", "{} there", "click {} on the remote screen", "the {} window on that screen"] if there
                                     else ["open {} on this Mac", "launch {} locally", "switch to my local {}", "open {} here, not on the remote"]).format(name)
                out[split].append(row("Screen Sharing", "not readable · remote screen", listed, request,
                                      listed.index(seen if there else local), {"case": "remote" if there else "local"}))

    if a.max_train and len(out["train"]) > a.max_train:
        keep = [r for r in out["train"] if r["meta"]["case"] in ("chatter", "session", "app", "remote", "local") or r["meta"].get("source") == "struct"]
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
        dups = sum(1 for r in rows if r["meta"].get("dup"))
        print(f"{name}: {len(rows)} rows · {cases} · repeated-name targets {dups}")


if __name__ == "__main__":
    main()
