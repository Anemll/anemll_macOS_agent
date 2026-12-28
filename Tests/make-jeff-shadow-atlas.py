"""Offline test fixtures from the downloaded OS-Atlas macOS AX annotations.

Usage: python3 Tests/make-jeff-shadow-atlas.py macos_splited.json > build/atlas.json
No screenshots, user recordings or network calls. Each request has a matching
and a target-removed version. Absence refers only to the supplied controls.
"""
import collections
import hashlib
import json
import pathlib
import random
import string
import sys


def examples(source):
    roles = {"AXRadioButton", "AXButton", "AXCheckBox", "AXPopUpButton", "AXDisclosureTriangle", "AXDockItem"}
    allowed = set(string.ascii_letters + string.digits + " &,.()-")
    screens = collections.defaultdict(set)
    for row in json.loads(source):
        for item in row["elements"]:
            title = item["instruction"].strip()
            role = item["data_type"]
            x, y, x2, y2 = item["bbox"]
            if (role in roles and 0 <= x < x2 <= 1 and 0 <= y < y2 <= 1
                    and 2 <= len(title) <= 35 and title[0].isalpha()
                    and set(title) <= allowed and title.casefold() not in {"true", "false"}):
                screens[row["img_filename"]].add((title, role, x, y, x2, y2))

    rng = random.Random(42)
    layouts = set()
    result = []
    for key in sorted(screens):
        controls = sorted(screens[key])
        labels = tuple(c[0].casefold() for c in controls)
        if len(set(labels)) != len(labels) or len(labels) < 2 or labels in layouts:
            continue
        layouts.add(labels)
        rng.shuffle(controls)
        chosen = rng.randrange(len(controls))
        request = "Click " + controls[chosen][0]
        for present in (True, False):
            shown = controls if present else controls[:chosen] + controls[chosen+1:]
            result.append(dict(request=request, expected=chosen+1 if present else 0,
                               targets=[c[0] for c in shown], roles=[c[1] for c in shown],
                               positions=[("left", "center", "right")[int(3*(x+x2)/2)]
                                          for _, _, x, _, x2, _ in shown]))
    rng.shuffle(result)
    if not result:
        raise ValueError("No eligible macOS controls")
    return result


if __name__ == "__main__":
    data = pathlib.Path(sys.argv[1]).read_bytes()
    fixtures = examples(data)
    print("OS-Atlas macOS", hashlib.sha256(data).hexdigest(),
          len(fixtures)//2, "unique layouts,", len(fixtures), "cases", file=sys.stderr)
    json.dump(fixtures, sys.stdout)
