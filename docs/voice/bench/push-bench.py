"""Precise cost of pushing pictures, and of Codex's hooks: turns alternate in one warmed conversation so
network drift hits every variant alike."""
import json, subprocess, sys, time, os, statistics

AUDIO, H, CWD = sys.argv[1], sys.argv[2], sys.argv[3]
ROUNDS = int(sys.argv[4]) if len(sys.argv) > 4 else 8
OFF = {"features.shell_tool": False, "features.unified_exec": False, "features.view_image": False,
       "features.web_search_request": False, "features.standalone_web_search": False, "features.apply_patch_freeform": False,
       "web_search": "disabled", "include_apply_patch_tool": False}
SCHEMA = {"type": "object", "additionalProperties": False, "required": ["actions", "understood"],
          "properties": {"actions": {"type": "array", "items": {"type": "string"}}, "understood": {"type": "string"}}}

def session(config):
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
    request("initialize", {"clientInfo": {"name": "bench", "version": "0"}}); send({"method": "initialized"})
    thread = request("thread/start", {"approvalPolicy": "never", "sandbox": "read-only", "ephemeral": True, "model": "gpt-6.3-astra",
                                      "serviceTier": "fast", "config": config,
                                      "baseInstructions": "You turn a spoken request for a Mac app into JSON actions."})["thread"]["id"]
    def turn(items):
        began = time.time(); first = None; hooks = 0; sent = None
        request("turn/start", {"threadId": thread, "effort": "low", "serviceTier": "fast", "outputSchema": SCHEMA, "input": items})
        while True:
            l = json.loads(proc.stdout.readline()); m = l.get("method")
            if m == "hook/started": hooks += 1
            if m == "item/completed" and l["params"]["item"]["type"] == "userMessage": sent = time.time() - began
            if m == "item/agentMessage/delta" and first is None: first = time.time() - began
            if m == "turn/completed": return first, time.time() - began, hooks, sent
    return proc, turn

audio = {"type": "localAudio", "path": os.path.join(AUDIO, "aac32k.m4a")}
def pic(name, when): return [{"type": "text", "text": f"Window at {when}:"}, {"type": "localImage", "path": os.path.join(H, name)}]
ASK = {"type": "text", "text": "Answer the phrase with actions; in understood say what you took it for."}
VARIANTS = {"no picture": [audio, ASK],
            "1 picture (now)": [audio] + pic("f4.jpg", "20:31:05 (now)") + [ASK],
            "3 pictures (since last)": [audio] + pic("f2.jpg", "20:31:00") + pic("f3.jpg", "20:31:03") + pic("f4.jpg", "20:31:05 (now)") + [ASK]}

for label, config in [("hooks on", OFF), ("hooks off", {**OFF, "features.codex_hooks": False, "features.hooks": False})]:
    proc, turn = session(config)
    turn([{"type": "text", "text": "(warm-up: answer no actions)"}])
    results = {k: [] for k in VARIANTS}
    hooks_seen = 0; sent_at = []
    for r in range(ROUNDS):
        for k, items in VARIANTS.items():
            first, done, hooks, sent = turn(items)
            results[k].append(first); hooks_seen = max(hooks_seen, hooks); sent_at.append(sent or 0)
    proc.terminate()
    print(f"== {label}: hook runs per turn {hooks_seen}, phrase handed to the model at {statistics.median(sent_at):.2f} s (median)")
    base = statistics.median(results["no picture"])
    for k, v in results.items():
        print(f"   {k:24} first token median {statistics.median(v):.2f} s  (+{statistics.median(v) - base:.2f})  mean {statistics.mean(v):.2f}  [{min(v):.2f}–{max(v):.2f}]", flush=True)
