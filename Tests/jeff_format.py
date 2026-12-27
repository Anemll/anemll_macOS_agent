"""How one control is described to Jeff from version 4 on. The host must build the same text.

    Name (kind) · container · position · n of m · near previous, next

- Name and kind first, exactly as before, so earlier training carries over.
- container: the innermost Accessibility container that says something (toolbar, sidebar list,
  table, list, sheet, dialog, popover, web page, tab group, menu bar, menu, browser), with its
  own title when macOS gives one. Left out when there is none. Never an inferred name.
- position: where the control's centre falls on a 3 by 3 grid of the window:
  top left, top, top right, left, center, right, bottom left, bottom, bottom right.
- n of m: only when m controls in the window share this name; n is reading order (top to bottom,
  then left to right).
- near: only for rows; the rows just before and after it in the same list.
- At most 5 options plus "none". Measured: 5 fit in one 256-token call, 8 do not.

Agreed with the implementing agent on 2026-12-26. Used by make-jeff-struct-teacher.py and
make-jeff-rows-v4.py.
"""
PLAIN = {"group", "scroll area", "split view", "cell", "row"}
ROWS = ["top", "", "bottom"]
COLS = ["left", "", "right"]
LIMIT = 5


def position(cell):
    words = (ROWS[cell[0]] + " " + COLS[cell[1]]).strip()
    return words or "center"


def container(control):
    for step in reversed(control.get("path", [])):
        if step["role"] not in PLAIN:
            return step["role"] + (": " + step["name"] if step.get("name") else "")
    return ""


def neighbours(controls, index):
    """Labels of the rows just before and after this row in the same container."""
    me = controls[index]
    if me["kind"] != "row":
        return []
    out = []
    for j in (index - 1, index + 1):
        if 0 <= j < len(controls) and controls[j]["kind"] == "row" and controls[j].get("path") == me.get("path") \
                and controls[j]["label"].lower() != me["label"].lower():
            out.append(controls[j]["label"][:24])
    return out


def describe(controls, index):
    c = controls[index]
    parts = [f'{c["label"]} ({c["kind"]})']
    box = container(c)
    if box:
        parts.append(box)
    if "state" in c:                      # for example "not in front", "remote screen"
        parts.append(c["state"])
    elif "cell" in c:
        parts.append(position(c["cell"]))
    if c.get("of", 1) > 1:
        parts.append(f'{c["nth"]} of {c["of"]}')
    near = neighbours(controls, index)
    if near:
        parts.append("near " + ", ".join(near))
    return " · ".join(parts)
