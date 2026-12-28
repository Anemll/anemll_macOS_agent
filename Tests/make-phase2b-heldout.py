#!/usr/bin/env python3
"""Build a strictly non-overlapping independent held-out macOS benchmark slice.

Draws real multi-step macOS click trajectories and single-step macOS control scenes
from AgentNet (`long-mac-index.jsonl`), strictly excluding:
  - all IDs in `held-out-id-exclusions.json`
  - all requests and control sets in `phase1/build/atlas.json`

Output JSON is consumed by `Tests/JeffWorkflowBenchmark.swift --heldout <path>`
and reported under `suite: "independent"` (strictly separate from synthetic and derived).
"""
import argparse
import hashlib
import json
from pathlib import Path
import random
import re


CLICK_RE = re.compile(
    r"""Click(?: on)?(?: the)? ["']([A-Za-z][A-Za-z0-9 &.,()/-]{1,30})["']"""
)
BAD_LABELS = {
    "true", "false", "button", "icon", "link", "menu", "tab", "window",
    "box", "field", "text", "item", "option", "click", "here", "this", "that",
    "delete", "quit", "send", "remove", "erase", "empty trash", "submit", "pay",
}


def clean_label(raw: str):
    s = " ".join(raw.strip().split())
    if not (2 <= len(s) <= 28):
        return None
    if not s[0].isalpha():
        return None
    if "," in s or ";" in s or "\n" in s:
        return None
    if s.casefold() in BAD_LABELS:
        return None
    if not all(c.isalnum() or c in " &.()/-" for c in s):
        return None
    return s


def load_exclusions(excl_path: Path, atlas_path: Path):
    excl_ids = set()
    if excl_path.exists():
        ex = json.loads(excl_path.read_text())
        for v in ex.values():
            if isinstance(v, list):
                excl_ids.update(str(x) for x in v)
    atlas_labels = set()
    atlas_requests = set()
    if atlas_path.exists():
        for row in json.loads(atlas_path.read_text()):
            atlas_requests.add(row["request"].casefold())
            for t in row["targets"]:
                atlas_labels.add(t.casefold())
    return excl_ids, atlas_labels, atlas_requests


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True, help="Root of anemll-agent-tests on M6 SSD")
    parser.add_argument("--atlas", type=Path, required=True, help="Existing phase1/build/atlas.json to exclude")
    parser.add_argument("--out", type=Path, required=True, help="Output JSON path for independent held-out suite")
    args = parser.parse_args()

    excl_ids, atlas_labels, atlas_requests = load_exclusions(
        args.root / "evaluation/held-out-id-exclusions.json",
        args.atlas,
    )
    index_path = args.root / "evaluation/long-mac-index.jsonl"
    index_rows = [json.loads(l) for l in index_path.read_text().splitlines() if l.strip()]

    rng = random.Random(20261228)
    agentnet_path = args.root / "datasets/candidates/AgentNet/agentnet_win_mac_18k.jsonl"

    trajectories = []
    label_pool = []
    seen_labels = set()

    with agentnet_path.open("rb") as f:
        for entry in index_rows:
            tid = str(entry["task_id"])
            if tid in excl_ids:
                continue
            f.seek(entry["offset"])
            row = json.loads(f.read(entry["length"]).decode("utf-8", errors="ignore"))
            clicks = []
            for st in row.get("traj", []):
                act = st.get("value", {}).get("action", "")
                m = CLICK_RE.search(act)
                if not m:
                    continue
                lbl = clean_label(m.group(1))
                if not lbl or lbl.casefold() in atlas_labels:
                    continue
                if lbl.casefold() not in {c.casefold() for c in clicks}:
                    clicks.append(lbl)
                if lbl.casefold() not in seen_labels:
                    seen_labels.add(lbl.casefold())
                    label_pool.append(lbl)
            if 3 <= len(clicks) <= 5:
                trajectories.append((tid, clicks))
            if len(trajectories) >= 60 and len(label_pool) >= 200:
                break

    if len(trajectories) < 20 or len(label_pool) < 80:
        raise SystemExit(f"Insufficient clean held-out trajectories ({len(trajectories)}) or labels ({len(label_pool)})")

    rng.shuffle(trajectories)
    rng.shuffle(label_pool)

    def pick_distractors(exclude_lower, count):
        out = []
        used = set(exclude_lower)
        for cand in label_pool:
            low = cand.casefold()
            if low in used:
                continue
            # Avoid substring containment with excluded labels on present tasks
            if any(low in e or e in low for e in used):
                continue
            out.append(cand)
            used.add(low)
            if len(out) == count:
                break
        return out

    cases = []

    # 1) 16 multi-step actionable trajectories (3-4 steps each, varying initial widths 2..5)
    widths_cycle = [2, 3, 4, 5]
    for i in range(16):
        tid, seq = trajectories[i]
        steps = seq[:4]
        req = ", then ".join(f"Click {lbl}" for lbl in steps)
        if req.casefold() in atlas_requests:
            continue
        stages = []
        init_w = widths_cycle[i % len(widths_cycle)]
        for s_idx, target in enumerate(steps):
            w = init_w if s_idx == 0 else ((i + s_idx) % 3) + 2
            dists = pick_distractors({lbl.casefold() for lbl in steps}, w - 1)
            ctrls = [target] + dists
            rng.shuffle(ctrls)
            stages.append({
                "windowTitle": f"MacApp · Step {s_idx + 1}",
                "controls": [{"label": c, "role": "AXButton"} for c in ctrls],
                "expectedLabel": target,
            })
        stages.append({
            "windowTitle": "MacApp · Complete",
            "controls": [{"label": "Close View", "role": "AXButton"}],
            "expectedLabel": None,
        })
        cases.append({
            "id": f"heldout_traj_{i:02d}_s{len(steps)}_w{init_w}",
            "sourceTaskId": tid,
            "request": req,
            "stages": stages,
            "expectAbstention": False,
            "expectUnresolved": False,
            "fourthScreenNeverAppears": False,
        })

    # 2) 4 multi-step unresolved regressions (final screen never appears) from held-out trajectories
    for j in range(4):
        tid, seq = trajectories[16 + j]
        steps = seq[:4]
        req = ", then ".join(f"Click {lbl}" for lbl in steps)
        stages = []
        for s_idx, target in enumerate(steps):
            dists = pick_distractors({lbl.casefold() for lbl in steps}, 2)
            ctrls = [target] + dists
            rng.shuffle(ctrls)
            stages.append({
                "windowTitle": f"MacApp · Step {s_idx + 1}",
                "controls": [{"label": c, "role": "AXButton"} for c in ctrls],
                "expectedLabel": target,
            })
        stages.append({
            "windowTitle": "MacApp · Complete",
            "controls": [{"label": "Close View", "role": "AXButton"}],
            "expectedLabel": None,
        })
        cases.append({
            "id": f"heldout_unres_{j:02d}_s{len(steps)}_w3",
            "sourceTaskId": tid,
            "request": req,
            "stages": stages,
            "expectAbstention": False,
            "expectUnresolved": True,
            "fourthScreenNeverAppears": True,
        })

    # 3) 20 single-step independent held-out control scenes across widths 1..4:
    #    4 present (widths 1, 2, 3, 4) + 16 absent (6 at w1, 6 at w2, 4 at w3)
    #    Drawn strictly from disjoint AgentNet trajectories [20..59].
    single_pool = []
    for tid, seq in trajectories[20:]:
        for lbl in seq:
            if lbl.casefold() not in {x[1].casefold() for x in single_pool}:
                single_pool.append((tid, lbl))
    rng.shuffle(single_pool)
    cursor = 0

    for w in [1, 2, 3, 4]:
        tid, target = single_pool[cursor]
        cursor += 1
        dists = pick_distractors({target.casefold()}, w - 1)
        ctrls = [target] + dists
        rng.shuffle(ctrls)
        cases.append({
            "id": f"heldout_single_pres_w{w}_{cursor:02d}",
            "sourceTaskId": tid,
            "request": f"Click {target}",
            "stages": [
                {"windowTitle": "MacApp · Workspace", "controls": [{"label": c, "role": "AXButton"} for c in ctrls], "expectedLabel": target},
                {"windowTitle": "MacApp · Done", "controls": [{"label": "Back", "role": "AXButton"}], "expectedLabel": None},
            ],
            "expectAbstention": False,
            "expectUnresolved": False,
            "fourthScreenNeverAppears": False,
        })

    for w, count in [(1, 6), (2, 6), (3, 4)]:
        for k in range(count):
            tid, missing_target = single_pool[cursor]
            cursor += 1
            dists = pick_distractors({missing_target.casefold()}, w)
            cases.append({
                "id": f"heldout_single_abs_w{w}_{k:02d}",
                "sourceTaskId": tid,
                "request": f"Click {missing_target}",
                "stages": [
                    {"windowTitle": "MacApp · Workspace", "controls": [{"label": c, "role": "AXButton"} for c in dists], "expectedLabel": None},
                ],
                "expectAbstention": True,
                "expectUnresolved": False,
                "fourthScreenNeverAppears": False,
            })

    payload = json.dumps(cases, indent=2)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(payload + "\n")
    digest = hashlib.sha256(payload.encode()).hexdigest()[:16]
    print(f"Wrote {len(cases)} strictly non-overlapping independent held-out cases to {args.out} (sha256={digest})")


if __name__ == "__main__":
    main()
