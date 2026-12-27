import sys, time, json, statistics as st
sys.path.insert(0, sys.argv[1])
import numpy as np
from api import Embedder

LABELS = ["Save","Save As…","Delete","Move to Trash","Preferences…","Settings","New Tab","Close Tab",
 "Reload This Page","Back","Forward","Share","Print…","Find…","Downloads","Bookmarks","History",
 "Zoom In","Zoom Out","Send","Reply","Reply All","Forward Message","Archive","Flag","Compose New Message",
 "Attach File","Bold","Italic","Underline","Undo","Redo","Copy","Paste","Select All","Export as PDF…",
 "Show Sidebar","Hide Toolbar","Enter Full Screen","Minimize","Search","Mute","Play","Pause","Next Track",
 "Previous Track","Volume","Add to Cart","Checkout","Sign In","Log Out","Help","Budget 2026","Q3 Report",
 "Inbox","Drafts","Sent","Junk","Calendar","Notes"]
# (command, acceptable labels) ; [] means nothing on screen should match
CASES = [
 ("click save",["Save"]),("press the save button",["Save"]),("save this under a different name",["Save As…"]),
 ("throw this away",["Move to Trash","Delete"]),("get rid of it",["Delete","Move to Trash"]),
 ("the trash icon",["Move to Trash","Delete"]),("open the options",["Preferences…","Settings"]),
 ("the gear",["Settings","Preferences…"]),("refresh",["Reload This Page"]),("go back",["Back"]),
 ("make it bigger",["Zoom In"]),("make the text smaller",["Zoom Out"]),("answer everyone",["Reply All"]),
 ("write a new email",["Compose New Message"]),("add an attachment",["Attach File"]),
 ("make this a PDF",["Export as PDF…"]),("print it",["Print…"]),("look for a word on this page",["Find…","Search"]),
 ("take that back",["Undo"]),("do it again",["Redo"]),("go fullscreen",["Enter Full Screen"]),
 ("skip this song",["Next Track"]),("stop the music",["Pause","Mute"]),("turn the sound off",["Mute"]),
 ("buy it",["Checkout","Add to Cart"]),("log me out",["Log Out"]),("the budget one",["Budget 2026"]),
 ("the quarterly report",["Q3 Report"]),("show my spam",["Junk"]),("unsent messages",["Drafts"]),
 ("what's the weather tomorrow",[]),("tell me a joke",[]),("how tall is mount everest",[]),
 ("don't delete it",["Delete"]),("do not send",["Send"]),
]
e = Embedder(compute=sys.argv[2])
e.embed_text("warm", role="query"); e.embed_text("warm", role="document")
t=[]; L=[]
for s in LABELS:
    a=time.perf_counter(); L.append(e.embed_text(s, role="document")); t.append((time.perf_counter()-a)*1e3)
L=np.stack(L)
print(json.dumps({"labels":len(LABELS),"doc_ms_p50":round(st.median(t),1),"doc_ms_max":round(max(t),1),"index_total_s":round(sum(t)/1e3,2)}))
qt=[]; top1=top3=0; n=0; pos_top=[]; neg_top=[]; rows=[]
for q,ok in CASES:
    a=time.perf_counter(); v=e.embed_text(q, role="query"); qt.append((time.perf_counter()-a)*1e3)
    s=L@v; order=np.argsort(-s); best=[LABELS[i] for i in order[:3]]
    margin=float(s[order[0]]-s[order[1]])
    rows.append((q, best, round(float(s[order[0]]),3), round(margin,3), ok))
    if ok and not q.startswith(("don't","do not")):
        n+=1; top1+= best[0] in ok; top3+= any(b in ok for b in best); pos_top.append(float(s[order[0]]))
    elif not ok: neg_top.append(float(s[order[0]]))
for r in rows: print(("OK " if (r[4] and r[1][0] in r[4]) else ("-- " if not r[4] else "XX ")), r[0], "->", r[1], r[2], "margin", r[3])
print(json.dumps({"scored":n,"top1":top1,"top3":top3,"query_ms_p50":round(st.median(qt),1),
 "top_score_when_match_min_med":[round(min(pos_top),3),round(st.median(pos_top),3)],
 "top_score_no_match":[round(x,3) for x in neg_top]}))
e.close()
