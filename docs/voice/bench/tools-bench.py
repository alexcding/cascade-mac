"""Astra through codex app-server: input tokens and time with Codex's own tools on and off, and how
long after the actions close in the streamed JSON the turn completes."""
import json, subprocess, sys, time, os

AUDIO, CWD = sys.argv[1], sys.argv[2]
ROUNDS = int(sys.argv[3]) if len(sys.argv) > 3 else 4
SCHEMA = {"type": "object", "additionalProperties": False, "required": ["for_app", "more", "actions", "heard", "understood"],
          "properties": {"for_app": {"type": "boolean"}, "more": {"type": "boolean"},
                         "actions": {"type": "array", "items": {"type": "object", "additionalProperties": False,
                                     "required": ["action", "target"], "properties": {"action": {"type": "string"}, "target": {"type": "string"}}}},
                         "heard": {"type": "string"}, "understood": {"type": "string"}}}
OFF = {"features.shell_tool": False, "features.unified_exec": False, "features.view_image": False,
       "features.web_search_request": False, "features.standalone_web_search": False, "features.apply_patch_freeform": False,
       "web_search": "disabled", "include_apply_patch_tool": False}

def actions_closed(text):
    i = text.find('"actions"')
    if i < 0: return False
    j = text.find('[', i)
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

def run(config):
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
    p = {"approvalPolicy": "never", "sandbox": "read-only", "ephemeral": True, "model": "gpt-6.3-astra", "serviceTier": "fast",
         "baseInstructions": "You turn a spoken request for a Mac app into JSON actions. Sessions: s1 payments, s2 new task. Tools: changes, terminal."}
    if config: p["config"] = config
    thread = request("thread/start", p)["thread"]["id"]
    out = []
    for r in range(ROUNDS):
        began = time.time(); text = ""; closed = None; item = None; usage = None
        request("turn/start", {"threadId": thread, "effort": "low", "serviceTier": "fast", "outputSchema": SCHEMA,
                               "input": [{"type": "localAudio", "path": os.path.join(AUDIO, "aac32k.m4a")}, {"type": "text", "text": "Answer."}]})
        while True:
            l = json.loads(proc.stdout.readline()); m = l.get("method")
            if m == "item/agentMessage/delta":
                text += l["params"].get("delta", "")
                if closed is None and actions_closed(text): closed = time.time() - began
            elif m == "item/completed" and l["params"]["item"]["type"] == "agentMessage": item = time.time() - began
            elif m == "thread/tokenUsage/updated": usage = l["params"]["tokenUsage"]["last"]
            elif m == "turn/completed": break
        done = time.time() - began
        print(f"  {'off' if config else 'on '} actions {closed and round(closed,2)}  item {item and round(item,2)}  turn {done:.2f}  "
              f"{usage['inputTokens']} in ({usage['cachedInputTokens']} cached) {usage['outputTokens']} out", flush=True)
        out.append((closed, done))
    proc.terminate()
    return out

for config in [None, OFF]:
    r = run(config)[1:]  # the first is the cold one
    print("  median actions", sorted(x[0] or 0 for x in r)[len(r)//2], "turn", sorted(x[1] for x in r)[len(r)//2], flush=True)
