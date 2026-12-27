#!/usr/bin/env python3
"""Seed rows for the Jeff macOS target-choice experiment (docs/CC-jeff-experiment.md).

Writes train.jsonl, dev.jsonl and final.jsonl in the System 1 row format
({state, options, instructions, label}). Everything here is synthetic and
hand-written. It proves the format and gives a first baseline. It is not the
training set: real rows come from captured windows and reviewed teacher labels.

    python3 Tests/make-jeff-rows.py OUT_DIR [--seed 0] [--per-intent 6]

The final split is one whole app (Music) that never appears in train or dev.
"""
import argparse, json, random
from pathlib import Path

# app -> window title -> controls. Each control: (label, kind)
APPS = {
 "Safari": ("Forge research", [("Back","button"),("Forward","button"),("Reload This Page","button"),("Share","button"),
            ("New Tab","button"),("Close Tab","button"),("Show Sidebar","button"),("Downloads","button"),
            ("Bookmarks","menu"),("History","menu"),("Zoom In","menu item"),("Zoom Out","menu item"),
            ("Find…","menu item"),("Print…","menu item"),("Forge research","tab"),("Pricing","tab")]),
 "Mail": ("Inbox", [("Reply","button"),("Reply All","button"),("Forward Message","button"),("Archive","button"),
            ("Move to Trash","button"),("Flag","button"),("Compose New Message","button"),("Attach File","button"),
            ("Send","button"),("Inbox","row"),("Drafts","row"),("Sent","row"),("Junk","row"),("Search","field")]),
 "Finder": ("Documents", [("Back","button"),("Forward","button"),("Share","button"),("Move to Trash","menu item"),
            ("New Folder","menu item"),("Get Info","menu item"),("Show Sidebar","menu item"),("Search","field"),
            ("Budget 2026","file"),("Q3 Report","file"),("Downloads","row"),("Applications","row")]),
 "Pages": ("Proposal", [("Save","menu item"),("Save As…","menu item"),("Export as PDF…","menu item"),("Print…","menu item"),
            ("Undo","menu item"),("Redo","menu item"),("Bold","button"),("Italic","button"),("Underline","button"),
            ("Find…","menu item"),("Enter Full Screen","menu item"),("Zoom In","menu item"),("Zoom Out","menu item")]),
 "System Settings": ("Sound", [("Mute","checkbox"),("Volume","slider"),("Wi-Fi","row"),("Bluetooth","row"),
            ("Displays","row"),("Sound","row"),("Search","field"),("Sign In","button"),("Help","button")]),
 "Music": ("Library", [("Play","button"),("Pause","button"),("Next Track","button"),("Previous Track","button"),
            ("Volume","slider"),("Mute","button"),("Search","field"),("Show Sidebar","menu item"),
            ("Enter Full Screen","menu item"),("Add to Library","button")]),
}

# label -> ways a person says it. No phrase may repeat a label word for word only.
SAY = {
 "Back": ["go back","take me to the previous page","back one"],
 "Forward": ["go forward","the page I just left, the other way"],
 "Reload This Page": ["refresh","reload it","load this again"],
 "Share": ["share this","send this to someone"],
 "New Tab": ["open another tab","give me a fresh tab"],
 "Close Tab": ["close this tab","get rid of this tab"],
 "Show Sidebar": ["show the side panel","bring the sidebar back"],
 "Downloads": ["show what I downloaded","my downloads"],
 "Bookmarks": ["my saved pages","open bookmarks"],
 "History": ["where have I been","pages I visited"],
 "Zoom In": ["make it bigger","enlarge the text"],
 "Zoom Out": ["make the text smaller","shrink it"],
 "Find…": ["look for a word on this page","search in this document"],
 "Print…": ["print it","send it to the printer"],
 "Reply": ["answer him","write back"],
 "Reply All": ["answer everyone","reply to the whole thread"],
 "Forward Message": ["pass this email along","forward this to someone"],
 "Archive": ["file this away","archive it"],
 "Move to Trash": ["throw this away","bin it"],
 "Flag": ["mark this as important","flag it"],
 "Compose New Message": ["write a new email","start a new message"],
 "Attach File": ["add an attachment","attach a document"],
 "Send": ["send it","fire it off"],
 "Drafts": ["unsent messages","the ones I haven't sent yet"],
 "Sent": ["mail I already sent","my outgoing mail"],
 "Junk": ["show my spam","the junk folder"],
 "Search": ["let me search","the search box"],
 "New Folder": ["make a folder","create a new directory"],
 "Get Info": ["show details for this","how big is this file"],
 "Budget 2026": ["the budget one","open the budget"],
 "Q3 Report": ["the quarterly report","third quarter report"],
 "Applications": ["my apps folder","where the programs are"],
 "Save": ["save this","keep my changes"],
 "Save As…": ["save this under a different name","save a copy with a new name"],
 "Export as PDF…": ["make this a PDF","export it as a PDF"],
 "Undo": ["take that back","undo that"],
 "Redo": ["do it again","put it back the way I had it"],
 "Bold": ["make it bold","thicker letters"],
 "Italic": ["slant this","italicize it"],
 "Underline": ["underline that","put a line under it"],
 "Enter Full Screen": ["go fullscreen","fill the whole display"],
 "Mute": ["turn the sound off","silence it"],
 "Volume": ["the loudness slider","adjust how loud it is"],
 "Wi-Fi": ["wireless settings","the network one"],
 "Bluetooth": ["pair my headphones","bluetooth settings"],
 "Displays": ["monitor settings","screen arrangement"],
 "Sign In": ["log me in","sign in"],
 "Help": ["I need help","open the help"],
 "Play": ["start the music","play it"],
 "Pause": ["stop the music","hold on, pause"],
 "Next Track": ["skip this song","next one"],
 "Previous Track": ["the song before","go back a track"],
 "Add to Library": ["keep this album","add it to my collection"],
 "Pricing": ["the pricing tab","the one about cost"],
 "Forge research": ["the research tab","the forge page"],
}
UNRELATED = ["what's the weather tomorrow","tell me a joke","how tall is mount everest",
             "what time is it in Tokyo","remind me why the sky is blue"]
NEGATE = ["don't {}", "do not {}", "wait, don't {}", "actually, never mind, do not {}"]
# Only phrases that start with a verb read naturally when negated.
VERBS = {"go","take","refresh","reload","load","share","send","open","give","close","get","show","bring","make","enlarge","shrink","look","search","print","answer","write","reply","pass","forward","file","archive","throw","bin","mark","flag","start","add","attach","fire","create","save","keep","export","undo","do","put","slant","italicize","underline","fill","turn","silence","adjust","pair","log","sign","play","stop","skip"}
INSTRUCTIONS = "Which control does the user mean?"
NONE = "none"
FIXED = {NONE: "No listed control fits, or the user asked not to act"}


def row(app, window, shown, request, label):
    options = {f"c{i+1}": f"{name} ({kind})" for i, (name, kind) in enumerate(shown)}
    options.update(FIXED)
    key = NONE if label is None else f"c{[n for n, _ in shown].index(label) + 1}"
    # Request is the last state field: the live-last prompt layout then puts
    # it after the options, so the window part can be reused as a prefix.
    return {"state": {"app": app, "window": window, "request": request},
            "options": options, "instructions": INSTRUCTIONS, "label": key,
            "meta": {"app": app, "target": label}}


def build(app, rng, per_intent):
    window, controls = APPS[app]
    names = [n for n, _ in controls]
    out = []
    for name in names:
        for phrase in SAY.get(name, []):
            for _ in range(per_intent):
                size = rng.choice([3, 5, 8, min(10, len(controls))])  # 10 keeps the prompt within one 256-token call
                others = [c for c in controls if c[0] != name]
                rng.shuffle(others)
                kind = dict(controls)[name]
                shown = others[:size - 1] + [(name, kind)]
                rng.shuffle(shown)
                case = rng.random()
                if case < 0.70:                      # target present
                    out.append(row(app, window, shown, phrase, name))
                elif case < 0.85:                    # target missing from the list
                    shown = [c for c in shown if c[0] != name] or others[:1]
                    out.append(row(app, window, shown, phrase, None))
                elif phrase.split()[0] not in VERBS:  # cannot be negated naturally
                    out.append(row(app, window, shown, phrase, name))
                else:                                # negated
                    out.append(row(app, window, shown, rng.choice(NEGATE).format(phrase), None))
    for phrase in UNRELATED:
        shown = controls[:]
        rng.shuffle(shown)
        out.append(row(app, window, shown[:rng.choice([3, 8])], phrase, None))
    rng.shuffle(out)
    return out


def main():
    p = argparse.ArgumentParser()
    p.add_argument("out", type=Path)
    p.add_argument("--seed", type=int, default=0)
    p.add_argument("--per-intent", type=int, default=6)
    a = p.parse_args()
    rng = random.Random(a.seed)
    a.out.mkdir(parents=True, exist_ok=True)
    train, dev = [], []
    for app in APPS:
        if app == "Music":
            continue
        rows = build(app, rng, a.per_intent)
        cut = int(len(rows) * 0.85)
        train += rows[:cut]
        dev += rows[cut:]
    final = build("Music", rng, a.per_intent)
    for name, rows in (("train", train), ("dev", dev), ("final", final)):
        (a.out / f"{name}.jsonl").write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows))
        none = sum(r["label"] == NONE for r in rows)
        print(f"{name}: {len(rows)} rows, {none} with no target")


if __name__ == "__main__":
    main()
