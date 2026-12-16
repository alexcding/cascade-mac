"""Pull against push: the picture attached to the turn, against Astra fetching it with Codex's view_image tool, against the tool offered but not needed."""
import json, subprocess, sys, time, os

AUDIO, IMAGES, CWD = sys.argv[1], sys.argv[2], sys.argv[3]
ROUNDS = int(sys.argv[4]) if len(sys.argv) > 4 else 3
VARIANTS = ["attached", "on-request", "on-request, not needed"]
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
    t = text.replace(" ", "")
    hits = 0
    hits += "642" in t
    hits += "3,972" in t or "3972" in t
    hits += "PROJ-007" in t.upper()
    hits += any(k in t.lower() for k in ["6urgent", "urgent:6", "6tickets", "urgent6", ";6", ":6", "6."]) or t.rstrip(".").endswith("6")
    return hits

def thread(variant):
    config = dict(OFF)
    if variant.startswith("on-request"): config["features.view_image"] = True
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
                                      "serviceTier": "fast", "config": config,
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
        picture = os.path.join(IMAGES, "jpg768.jpg")
        if variant == "attached":
            items.append({"type": "localImage", "path": picture}); items.append({"type": "text", "text": QUESTION})
        elif variant == "on-request":
            items.append({"type": "text", "text": QUESTION + f" A picture of the window is at {picture}: view it only if you need it."})
        else:
            items.append({"type": "text", "text": "Answer the phrase with actions; in understood say what you took it for. " + f"A picture of the window is at {picture}: view it only if you need it."})
        closed, done, usage, text, first = turn(items)
        understood = json.loads(text).get("understood", "") if text.strip().startswith("{") else text
        rows.append((closed or done, done, usage["inputTokens"] - usage["cachedInputTokens"], usage["inputTokens"], score(understood), understood, first or done))
    proc.terminate()
    return rows

print(f"{'variant':12} {'size':>7} {'1st tok':>8} {'actions':>8} {'turn':>6} {'new tok':>8} {'read':>5}  answer")
for variant in VARIANTS:
    size = 0
    rows = thread(variant)
    med = lambda k: sorted(r[k] for r in rows)[len(rows) // 2]
    print(f"{variant[:22]:22} {size//1024:6}K {med(6):7.2f}s {med(0):7.2f}s {med(1):5.2f}s {med(2):8} {min(r[4] for r in rows)}/4   {rows[-1][5][:110]}", flush=True)
