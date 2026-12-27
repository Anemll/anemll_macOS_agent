#!/usr/bin/env python3
"""Screen2AX-Tree parquet -> one line per window, keeping what extract-ax-screens.py drops:
duplicate names, each control's ancestors, its place in the window and the text beside it.

    python -I Tests/extract-ax-structure.py DATASET_DIR OUT.jsonl

Each control: label, kind (host vocabulary, see JeffShadow.kind), path (ancestor roles with
names, outermost first), cell (row and column of a 3 by 3 grid over the window), box
(window-relative, 0..1), near (closest text in the same container), nth (order among
controls with the same name, reading order). The output format is raw on purpose: the text
Jeff is shown is chosen later, in the row builder.
Reads trees only, never images. The dataset is untrusted data: run with -I. Needs pyarrow.
"""
import glob, json, os, re, sys
import pyarrow.parquet as pq

KIND = {"AXButton": "button", "AXRadioButton": "button", "AXMenuButton": "button", "AXDisclosureTriangle": "button",
        "AXLink": "link", "AXCheckBox": "checkbox", "AXSwitch": "checkbox", "AXPopUpButton": "menu", "AXMenu": "menu",
        "AXMenuItem": "menu item", "AXComboBox": "field", "AXSlider": "slider", "AXTab": "tab", "AXRow": "row"}
CONTAINER = {"AXToolbar": "toolbar", "AXOutline": "sidebar list", "AXTable": "table", "AXList": "list", "AXSheet": "sheet",
             "AXTabGroup": "tab group", "AXWebArea": "web page", "AXScrollArea": "scroll area", "AXSplitGroup": "split view",
             "AXGroup": "group", "AXRow": "row", "AXCell": "cell", "AXPopover": "popover", "AXDrawer": "drawer",
             "AXMenuBar": "menu bar", "AXMenu": "menu", "AXDialog": "dialog", "AXBrowser": "browser", "AXRadioGroup": "group"}
TEXT = {"AXStaticText", "AXHeading"}


def pair(text):
    try:
        a, b = str(text).split(";")
        return float(a), float(b)
    except Exception:
        return None


def name(node):
    for key in ("name", "description", "value"):
        s = node.get(key)
        if isinstance(s, str) and s.strip():
            return re.sub(r"\s+", " ", s).strip()
    return ""


def ok(label):
    return 0 < len(label) <= 64 and "://" not in label and "@" not in label and "/" not in label and re.search(r"[^\W\d_]{2,}", label)


def window(root):
    size = pair(root.get("size"))
    if not size or size[0] <= 0 or size[1] <= 0:
        return None
    found, count = [], 0

    def walk(node, path, texts):
        nonlocal count
        count += 1
        if count > 4000 or not isinstance(node, dict):
            return
        role = node.get("role")
        kids = [c for c in (node.get("children") or []) if isinstance(c, dict)]
        if role in KIND:
            label = name(node) if role != "AXRow" else next((name(d) for k in kids for d in [k] + (k.get("children") or [])
                                                               if isinstance(d, dict) and d.get("role") in TEXT and name(d)), "")
            pos, dim = pair(node.get("position")), pair(node.get("size"))
            if ok(label) and pos and dim and dim[0] > 0 and dim[1] > 0:
                cx, cy = (pos[0] + dim[0] / 2) / size[0], (pos[1] + dim[1] / 2) / size[1]
                if 0 <= cx <= 1 and 0 <= cy <= 1:
                    near = min(((abs(t[1] - cx) + abs(t[2] - cy), t[0]) for t in texts if t[0].lower() != label.lower()), default=(9, ""))
                    found.append({"label": label, "kind": KIND[role], "path": path[-5:],
                                  "cell": [min(2, int(cy * 3)), min(2, int(cx * 3))],
                                  "box": [round(pos[0] / size[0], 3), round(pos[1] / size[1], 3), round(dim[0] / size[0], 3), round(dim[1] / size[1], 3)],
                                  "near": near[1] if near[0] < 0.25 else ""})
        here = path
        if role in CONTAINER:
            title = name(node) if role not in ("AXRow", "AXCell") else ""
            here = path + [{"role": CONTAINER[role], "name": title[:40] if ok(title) else ""}]
        # Text directly inside this container is what a person would read beside its controls.
        local = []
        for k in kids:
            if k.get("role") in TEXT and ok(name(k)):
                p, d = pair(k.get("position")), pair(k.get("size"))
                if p and d:
                    local.append((name(k)[:40], (p[0] + d[0] / 2) / size[0], (p[1] + d[1] / 2) / size[1]))
        scope = local if role in ("AXRow", "AXCell", "AXGroup") and local else texts + local
        for k in kids:
            walk(k, here, scope[-40:])

    walk(root, [], [])
    order = {}
    for c in sorted(found, key=lambda c: (c["box"][1], c["box"][0])):
        key = c["label"].lower()
        order[key] = order.get(key, 0) + 1
        c["nth"] = order[key]
    for c in found:
        c["of"] = order[c["label"].lower()]
    return found


def main():
    source, target = sys.argv[1], sys.argv[2]
    files = sorted(glob.glob(os.path.join(source, "**", "*.parquet"), recursive=True))
    print("columns", pq.ParquetFile(files[0]).schema.names)
    total = kept = controls = dup_windows = dup_controls = 0
    with open(target, "w") as out:
        for path in files:
            for batch in pq.ParquetFile(path).iter_batches(batch_size=32, columns=["accessibility"]):
                for cell in batch.column(0):
                    total += 1
                    try:
                        tree = json.loads(cell.as_py())
                    except Exception:
                        continue
                    root = tree[0] if isinstance(tree, list) and tree else tree
                    found = window(root) if isinstance(root, dict) else None
                    if not found or len(found) < 4:
                        continue
                    kept += 1; controls += len(found)
                    dups = sum(1 for c in found if c["of"] > 1)
                    dup_windows += dups > 0; dup_controls += dups
                    title = root.get("name") if isinstance(root.get("name"), str) else ""
                    out.write(json.dumps({"screen": total - 1, "window": title.strip()[:64], "controls": found}, ensure_ascii=False) + "\n")
    print(f"screens {total} · kept {kept} · controls {controls} · windows with duplicate names {dup_windows} · controls in duplicates {dup_controls}")


if __name__ == "__main__":
    main()
