#!/usr/bin/env python3
"""Turn Screen2AX-Tree parquet files into one line per window: the labels the
host's visibleControls(labelsOnly:) would list. Reads trees only, never images.

    python -I Tests/extract-ax-screens.py DATASET_DIR OUT.jsonl

Mirrors AgentPointer.visibleControls and SpeechScene.eligible. Keep in step.
Needs pyarrow. The dataset is untrusted data: run with -I.
"""
import glob, json, os, re, sys
import pyarrow.parquet as pq

KIND = {"AXButton": "button", "AXLink": "link", "AXRadioButton": "radio button", "AXCheckBox": "checkbox",
        "AXPopUpButton": "pop-up", "AXMenuButton": "menu button", "AXComboBox": "combo box", "AXSlider": "slider",
        "AXDisclosureTriangle": "disclosure", "AXTab": "tab", "AXSwitch": "switch"}
FIELDS = {"AXTextField", "AXTextArea"}          # never listed, never entered


def pair(text):
    try:
        a, b = str(text).split(";")
        return float(a), float(b)
    except Exception:
        return None


def words(text):
    return " ".join(re.findall(r"[^\W_]+", text.lower()))


def eligible(label):
    return (0 < len(label) <= 64 and "://" not in label and "@" not in label and "/" not in label
            and "CC-" not in label and words(label) and "\n" not in label)


def controls(root):
    size = pair(root.get("size"))
    if not size or size[0] <= 0 or size[1] <= 0:
        return None
    out, seen, queue, index = [], set(), [root], 0
    while index < len(queue) and index < 4000:
        node = queue[index]; index += 1
        role = node.get("role")
        if role in FIELDS:
            continue
        if role in KIND:
            label = next((s.strip() for s in (node.get("name"), node.get("description")) if isinstance(s, str) and s.strip()), "")
            pos, dim = pair(node.get("position")), pair(node.get("size"))
            # Positions are window-relative here. Keep a control whose centre is inside the window.
            inside = pos and dim and dim[0] > 0 and dim[1] > 0 and 0 <= pos[0] + dim[0] / 2 <= size[0] and 0 <= pos[1] + dim[1] / 2 <= size[1]
            key = words(label)
            if inside and eligible(label) and key not in seen:
                seen.add(key)
                out.append({"label": label, "kind": KIND[role]})
        queue.extend(c for c in (node.get("children") or []) if isinstance(c, dict))
    return out


def main():
    source, target = sys.argv[1], sys.argv[2]
    files = sorted(glob.glob(os.path.join(source, "**", "*.parquet"), recursive=True))
    kept = total = labels = 0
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
                    if not isinstance(root, dict):
                        continue
                    found = controls(root)
                    title = root.get("name") if isinstance(root.get("name"), str) else ""
                    if not found or len(found) < 4:
                        continue
                    kept += 1; labels += len(found)
                    out.write(json.dumps({"screen": total - 1, "window": title.strip()[:64], "controls": found}, ensure_ascii=False) + "\n")
    print(f"screens {total} · kept {kept} (4 or more listable labels) · labels {labels}")


if __name__ == "__main__":
    main()
