"""Times GPT-6.3 Astra through `codex app-server` on the same phrase in several audio formats."""
import json, subprocess, sys, time, os

AUDIO = sys.argv[1]
CWD = sys.argv[2]
ROUNDS = int(sys.argv[3]) if len(sys.argv) > 3 else 3
FILES = ["wav16k.wav", "aac32k.m4a"]
SCHEMA = {"type": "object", "additionalProperties": False, "required": ["heard", "action"],
          "properties": {"heard": {"type": "string"}, "action": {"type": "string"}}}

proc = subprocess.Popen(["codex", "app-server"], cwd=CWD, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                        stderr=subprocess.DEVNULL, text=True, bufsize=1)
next_id = 0

def send(obj):
    proc.stdin.write(json.dumps(obj) + "\n"); proc.stdin.flush()

def request(method, params):
    global next_id
    next_id += 1
    send({"id": next_id, "method": method, "params": params})
    while True:
        line = json.loads(proc.stdout.readline())
        if line.get("id") == next_id and "method" not in line:
            if "error" in line: raise SystemExit(f"{method}: {line['error']}")
            return line["result"]
        if "id" in line and "method" in line:
            send({"id": line["id"], "error": {"code": -32601, "message": "no"}})

request("initialize", {"clientInfo": {"name": "bench", "version": "0"}})
send({"method": "initialized"})
models = request("model/list", {})
for m in models.get("data", models.get("models", [])):
    if "astra" in json.dumps(m):
        print("model:", m.get("id") or m.get("model"), "efforts:",
              [e.get("reasoningEffort", e) if isinstance(e, dict) else e for e in m.get("supportedReasoningEfforts", [])],
              "default:", m.get("defaultReasoningEffort"))
effort = os.environ.get("EFFORT", "low")
tier = os.environ.get("TIER", "fast")
params = {"approvalPolicy": "never", "sandbox": "read-only", "ephemeral": True, "model": "gpt-6.3-astra",
          "baseInstructions": "You turn a spoken request for a Mac app into JSON: what was heard and the action."}
if tier: params["serviceTier"] = tier
thread = request("thread/start", params)["thread"]["id"]

def turn(path):
    p = {"threadId": thread, "input": [{"type": "localAudio", "path": path}, {"type": "text", "text": "Answer."}],
         "outputSchema": SCHEMA, "effort": effort}
    if tier: p["serviceTier"] = tier
    began = time.time()
    request("turn/start", p)
    first = None; answer = ""; usage = None
    while True:
        line = json.loads(proc.stdout.readline())
        method = line.get("method")
        if method and first is None and method.startswith(("item/agentMessage/delta", "item/reasoning")):
            first = time.time() - began
        if method == "thread/tokenUsage/updated":
            usage = line["params"]["tokenUsage"]["last"]
        if method == "item/completed" and line["params"]["item"]["type"] == "agentMessage":
            answer = line["params"]["item"]["text"]
        if method == "turn/completed":
            err = (line["params"]["turn"].get("error") or {}).get("message")
            return time.time() - began, first, answer, usage, err

print(f"effort={effort} tier={tier}")
results = {f: [] for f in FILES}
for r in range(ROUNDS):
    for f in FILES:
        total, first, answer, usage, err = turn(os.path.join(AUDIO, f))
        results[f].append(total)
        u = f"{usage.get('inputTokens')} in ({usage.get('cachedInputTokens')} cached), {usage.get('outputTokens')} out" if usage else ""
        print(f"{f:12} {total:5.2f}s first {first if first is None else round(first, 2)}  {u}  {err or answer}")
print("median:")
for f, ts in results.items():
    ts = sorted(ts); print(f"  {f:12} {ts[len(ts)//2]:.2f}s  (all {', '.join(f'{t:.2f}' for t in ts)})")
proc.terminate()
