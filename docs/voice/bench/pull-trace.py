"""Where a pulled picture's time goes: every app-server event of a turn, with its time from the turn's
start. Pull through Codex's view_image, and through a tool of our own (a dynamic tool the client answers
with the picture), against a push."""
import json, subprocess, sys, time, os, base64

AUDIO, PICTURE, CWD = sys.argv[1], sys.argv[2], sys.argv[3]
OFF = {"features.shell_tool": False, "features.unified_exec": False, "features.view_image": False,
       "features.web_search_request": False, "features.standalone_web_search": False, "features.apply_patch_freeform": False,
       "web_search": "disabled", "include_apply_patch_tool": False}
SCHEMA = {"type": "object", "additionalProperties": False, "required": ["actions", "understood"],
          "properties": {"actions": {"type": "array", "items": {"type": "string"}}, "understood": {"type": "string"}}}
Q = "Answer the phrase with actions. In understood: the number of the pull request 'Stabilise new video startup events'."
LOOK = {"name": "look", "description": "Returns a picture of the app's window now.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False}}

def session(config, dynamic):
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
    request("initialize", {"clientInfo": {"name": "bench", "version": "0"}, "capabilities": {"experimentalApi": True}})
    send({"method": "initialized"})
    p = {"approvalPolicy": "never", "sandbox": "read-only", "ephemeral": True, "model": "gpt-6.3-astra", "serviceTier": "fast",
         "config": config, "baseInstructions": "You turn a spoken request for a Mac app into JSON actions."}
    if dynamic: p["dynamicTools"] = [LOOK]
    thread = request("thread/start", p)["thread"]["id"]
    def turn(items, label):
        began = time.time(); log = []; usage = None
        request("turn/start", {"threadId": thread, "effort": "low", "serviceTier": "fast", "outputSchema": SCHEMA, "input": items})
        seen = set()
        while True:
            l = json.loads(proc.stdout.readline()); m = l.get("method"); t = time.time() - began
            if "id" in l and m:  # a request to us: our own tool
                data = base64.b64encode(open(PICTURE, "rb").read()).decode()
                log.append(f"{t:6.2f}  tool call asked: {m} {json.dumps(l.get('params', {}))[:80]}")
                send({"id": l["id"], "result": {"success": True, "contentItems": [
                    {"type": "inputImage", "imageUrl": f"data:image/jpeg;base64,{data}"}]}})
                log.append(f"{time.time() - began:6.2f}  tool answered with the picture")
                continue
            if m == "thread/tokenUsage/updated": usage = l["params"]["tokenUsage"]["last"]
            key = m
            if m in ("item/started", "item/completed"): key = f"{m} {l['params']['item']['type']}"
            if m and ("delta" not in m or key not in seen):
                seen.add(key); log.append(f"{t:6.2f}  {key}")
            if m == "turn/completed":
                print(f"--- {label}: {t:.2f} s, {usage and usage['inputTokens']} in ({usage and usage['cachedInputTokens']} cached)")
                for line in log: print("   ", line)
                return
    return proc, turn

audio = {"type": "localAudio", "path": os.path.join(AUDIO, "aac32k.m4a")}
proc, turn = session(OFF, False)
turn([{"type": "text", "text": "(warm-up: answer no actions)"}], "warm-up")
turn([audio, {"type": "localImage", "path": PICTURE}, {"type": "text", "text": Q}], "push")
turn([audio, {"type": "localImage", "path": PICTURE}, {"type": "text", "text": Q}], "push again")
proc.terminate()

config = dict(OFF); config["features.view_image"] = True
proc, turn = session(config, False)
turn([{"type": "text", "text": "(warm-up: answer no actions)"}], "warm-up")
for n in range(2):
    turn([audio, {"type": "text", "text": Q + f" A picture of the window is at {PICTURE}: view it."}], f"pull with view_image #{n+1}")
proc.terminate()

proc, turn = session(OFF, True)
turn([{"type": "text", "text": "(warm-up: answer no actions)"}], "warm-up")
for n in range(2):
    turn([audio, {"type": "text", "text": Q + " Call look to see the window."}], f"pull with our own look tool #{n+1}")
proc.terminate()
