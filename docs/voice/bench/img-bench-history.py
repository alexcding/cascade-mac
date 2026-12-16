"""Timestamped picture history: latest only, the changes since the last phrase (an error banner in an older frame), and a picture sent only on the first turn."""
import json, subprocess, sys, time, os

AUDIO, IMAGES, CWD = sys.argv[1], sys.argv[2], sys.argv[3]
ROUNDS = int(sys.argv[4]) if len(sys.argv) > 4 else 3
VARIANTS = ["latest only, asks about the error", "changes since last, asks about the error", "changes since last, plain command", "unchanged, asks about the PR (picture from an earlier turn)"]
SCHEMA = {"type": "object", "additionalProperties": False, "required": ["for_app", "more", "actions", "heard", "understood"],
          "properties": {"for_app": {"type": "boolean"}, "more": {"type": "boolean"},
                         "actions": {"type": "array", "items": {"type": "object", "additionalProperties": False,
                                     "required": ["action", "target"], "properties": {"action": {"type": "string"}, "target": {"type": "string"}}}},
                         "heard": {"type": "string"}, "understood": {"type": "string"}}}
OFF = {"features.shell_tool": False, "features.unified_exec": False, "features.view_image": False,
       "features.web_search_request": False, "features.standalone_web_search": False, "features.apply_patch_freeform": False,
       "web_search": "disabled", "include_apply_patch_tool": False}
QUESTION = ("Answer the phrase with actions. Then in understood, from the screenshot if there is one, give: the number of the "
            "pull request 'Stabilise new video startup events'; the AI spend amount; the ticket key that is In QA about a radio; "
            "how many tickets are urgent. Write ? for any you cannot read.")
TRUTH = {"642": "642", "3,972": "3,972", "PROJ-007": "PROJ-007", "6 urgent": "6"}

def actions_closed(text):
    i = text.find('"actions"'); j = text.find('[', i) if i >= 0 else -1
    if j < 0: return False
    depth, instr, esc = 0, False, False
    for c in text[j:]:
        if instr:
            if esc: esc = False
            elif c == '\\': esc = True
            elif c == '"': instr = False
        elif c == '"': instr = True
        elif c in '[{': depth += 1
        elif c in ']}':
            depth -= 1
            if depth == 0: return True
    return False

def score(text):
    if "provision" in text.lower(): return 4
    if "642" in text: return 4
    t = text.replace(" ", "")
    hits = 0
    hits += "642" in t
    hits += "3,972" in t or "3972" in t
    hits += "PROJ-007" in t.upper()
    hits += any(k in t.lower() for k in ["6urgent", "urgent:6", "6tickets", "urgent6", ";6", ":6", "6."]) or t.rstrip(".").endswith("6")
    return hits

def thread(variant):
    proc = subprocess.Popen(["codex", "app-server"], cwd=CWD, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, text=True, bufsize=1)
    ids = [0]
    def send(o): proc.stdin.write(json.dumps(o) + "\n"); proc.stdin.flush()
    def request(m, p):
        ids[0] += 1; send({"id": ids[0], "method": m, "params": p})
        while True:
            l = json.loads(proc.stdout.readline())
            if l.get("id") == ids[0] and "method" not in l:
                if "error" in l: raise SystemExit(f"{m}: {l['error']}")
                return l["result"]
            if "id" in l and "method" in l: send({"id": l["id"], "error": {"code": -32601, "message": "no"}})
    request("initialize", {"clientInfo": {"name": "bench", "version": "0"}}); send({"method": "initialized"})
    thread = request("thread/start", {"approvalPolicy": "never", "sandbox": "read-only", "ephemeral": True, "model": "gpt-6.3-astra",
                                      "serviceTier": "fast", "config": OFF,
                                      "baseInstructions": "You turn a spoken request for a Mac app into JSON actions. Sessions: s1 payments, s2 new task. Tools: changes, terminal."})["thread"]["id"]
    def turn(items):
        began = time.time(); text = ""; closed = None; usage = None; first = None
        request("turn/start", {"threadId": thread, "effort": "low", "serviceTier": "fast", "outputSchema": SCHEMA, "input": items})
        while True:
            l = json.loads(proc.stdout.readline()); m = l.get("method")
            if m == "item/agentMessage/delta":
                if first is None: first = time.time() - began
                text += l["params"].get("delta", "")
                if closed is None and actions_closed(text): closed = time.time() - began
            elif m == "item/completed" and l["params"]["item"]["type"] == "agentMessage": text = l["params"]["item"]["text"]
            elif m == "thread/tokenUsage/updated": usage = l["params"]["tokenUsage"]["last"]
            elif m == "turn/completed": return closed, time.time() - began, usage, text, first
    turn([{"type": "text", "text": "(warm-up: no phrase; answer no actions)"}])
    rows = []
    for _ in range(ROUNDS):
        items = [{"type": "localAudio", "path": os.path.join(AUDIO, "aac32k.m4a")}]
        H = os.path.join(IMAGES, "history")
        ERR = "Answer the phrase with actions. Then in understood: what did the error that showed on screen a moment ago say? Write ? if you cannot tell."
        PLAIN = "Answer the phrase with actions; in understood say what you took it for."
        PR = "Answer the phrase with actions. Then in understood: what is the number of the pull request 'Stabilise new video startup events'? Write ? if you cannot tell."
        def pic(name, when): return [{"type": "text", "text": f"Window at {when}:"}, {"type": "localImage", "path": os.path.join(H, name)}]
        if variant.startswith("latest only"):
            items += pic("f4.jpg", "20:31:05 (now)") + [{"type": "text", "text": ERR}]
        elif variant.startswith("changes since last, asks"):
            items += pic("f2.jpg", "20:31:00") + pic("f3.jpg", "20:31:03") + pic("f4.jpg", "20:31:05 (now)") + [{"type": "text", "text": ERR}]
        elif variant.startswith("changes since last, plain"):
            items += pic("f2.jpg", "20:31:00") + pic("f3.jpg", "20:31:03") + pic("f4.jpg", "20:31:05 (now)") + [{"type": "text", "text": PLAIN}]
        else:
            if not rows: items += pic("f1.jpg", "20:30:00")
            else: items.append({"type": "text", "text": "The window has not changed since the last picture."})
            items.append({"type": "text", "text": PR})
        closed, done, usage, text, first = turn(items)
        understood = json.loads(text).get("understood", "") if text.strip().startswith("{") else text
        rows.append((closed or done, done, usage["inputTokens"] - usage["cachedInputTokens"], usage["inputTokens"], score(understood), understood, first or done))
    proc.terminate()
    return rows

print(f"{'scenario':44} {'1st tok':>8} {'actions':>8} {'turn':>6} {'new tok':>8} {'read':>5}  answer")
for variant in VARIANTS:
    size = 0
    rows = thread(variant)
    rows = rows if not variant.startswith("unchanged") else rows[1:]
    med = lambda k: sorted(r[k] for r in rows)[len(rows) // 2]
    print(f"{variant[:44]:44} {med(6):7.2f}s {med(0):7.2f}s {med(1):5.2f}s {med(2):8} {'right' if min(r[4] for r in rows) == 4 else 'WRONG'}  {rows[-1][5][:90]}", flush=True)
