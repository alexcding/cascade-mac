"""What extra context costs a phrase: audio only, plus 1.5K tokens of screen text, plus a 640 px and a 1280 px window picture."""
import json, subprocess, sys, time, os

AUDIO, CWD = sys.argv[1], sys.argv[2]
# Two pictures of the app window beside the audio folder: screen1280.png and screen640.png.
PICTURES = os.path.dirname(os.path.abspath(AUDIO))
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
        kind = ["audio", "+image 1280", "+image 640", "+text 1.5K"][r % 4]
        items = [{"type": "localAudio", "path": os.path.join(AUDIO, "aac32k.m4a")}]
        if kind == "+image 1280": items.append({"type": "localImage", "path": os.path.join(PICTURES, "screen1280.png")})
        if kind == "+image 640": items.append({"type": "localImage", "path": os.path.join(PICTURES, "screen640.png")})
        items.append({"type": "text", "text": ("Answer." + (chr(10) + EXTRA if kind == "+text 1.5K" else ""))})
        request("turn/start", {"threadId": thread, "effort": "low", "serviceTier": "fast", "outputSchema": SCHEMA, "input": items})
        while True:
            l = json.loads(proc.stdout.readline()); m = l.get("method")
            if m == "item/agentMessage/delta":
                text += l["params"].get("delta", "")
                if closed is None and actions_closed(text): closed = time.time() - began
            elif m == "item/completed" and l["params"]["item"]["type"] == "agentMessage": item = time.time() - began
            elif m == "thread/tokenUsage/updated": usage = l["params"]["tokenUsage"]["last"]
            elif m == "turn/completed": break
        done = time.time() - began
        print(f"  {kind:12} actions {closed and round(closed,2)}  item {item and round(item,2)}  turn {done:.2f}  "
              f"{usage['inputTokens']} in ({usage['cachedInputTokens']} cached) {usage['outputTokens']} out", flush=True)
        out.append((closed, done))
    proc.terminate()
    return out


import itertools
EXTRA = "Visible in the terminal:" + chr(10) + chr(10).join(f"line {n}: cargo test voice -- running test voice::intent::tests::case_{n} ... ok" for n in range(40))
def variants():
    proc_run(OFF)
rows = run(OFF)
