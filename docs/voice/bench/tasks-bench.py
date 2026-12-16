"""Voice tasks against GPT-6.3 Astra: (1) does the longer prompt slow an ordinary phrase (old prompt vs new,
alternating, time until the actions are closed), and (2) does Astra open, act on and close tasks correctly."""
import json, re, subprocess, sys, time, statistics

SRC, CWD = sys.argv[1], sys.argv[2]
ROUNDS = int(sys.argv[3]) if len(sys.argv) > 3 else 6
src = open(SRC).read()

def rust_str(name):
    raw = re.search(r'const %s: &str = "(.*?)";\n' % name, src, re.S).group(1)
    raw = re.sub(r'\\\n\s*', '', raw)
    return raw.replace('\\n', '\n').replace('\\"', '"')

NEW_INSTR = rust_str("INSTRUCTIONS")
NEW_SCHEMA = json.loads(re.search(r'const SCHEMA: &str = r#"(.*?)"#;', src, re.S).group(1))
# The prompt before tasks: without the say line, the task paragraph and tasks in the answer's shape.
OLD_INSTR = NEW_INSTR
OLD_INSTR = re.sub(r'- say: .*?\n', '', OLD_INSTR)
OLD_INSTR = OLD_INSTR.replace(' or say.', '.')
OLD_INSTR = re.sub(r'A request that goes on, or waits.*?Most phrases change no task: answer tasks \[\]\.\n\n', '', OLD_INSTR, flags=re.S)
OLD_INSTR = OLD_INSTR.replace(', "tasks": [{"op", "id", "title", "wake", "session", "match", "minutes", "note"}]', '')
assert len(OLD_INSTR) < len(NEW_INSTR) - 1000, (len(OLD_INSTR), len(NEW_INSTR))
OLD_SCHEMA = json.loads(json.dumps(NEW_SCHEMA))
del OLD_SCHEMA["properties"]["tasks"]; OLD_SCHEMA["required"].remove("tasks")
OLD_SCHEMA["properties"]["actions"]["items"]["properties"]["action"]["enum"].remove("say")
OFF = {"features.shell_tool": False, "features.unified_exec": False, "features.view_image": False,
       "features.web_search_request": False, "features.standalone_web_search": False, "features.apply_patch_freeform": False,
       "web_search": "disabled", "include_apply_patch_tool": False}

SCREEN = """On screen now:
Main window shows: the session fix-payments-retry
Its pane shows the tab: Terminal
Keyboard focus: the terminal

Sessions (sidebar order):
- id: s1 — name: fix-payments-retry
- id: s2 — name: tvplayer-startup-events
- id: s3 — name: billing-export

The session on screen: fix-payments-retry (s1)

Open tabs of its pane:
- id: p1 — name: GitHub

Tools its pane can show now: changes, files, terminal, chat

Commands available now:
- id: runProject — name: Run
- id: newTab — name: New Tab
- id: newSession — name: New Session

Elements on screen:
- id: e1 — name: button — Settings
- id: e2 — name: row — fix-payments-retry (selected)
- id: e3 — name: row — tvplayer-startup-events"""

def message(heard=None, tasks=(), wake=None):
    if wake:
        head = ("Heard:\n(no one spoke: the open tasks were woken by this) " + wake + "\n\nContinue the open tasks this concerns, "
                "silently: act only where it asks something of a task, check the screen before repeating what a note says was done, "
                "and answer a note or done for each task you acted for. for_app is true.")
    else:
        head = "Heard:\n- " + heard
    t = ("Open tasks:\n" + "\n".join(f"- id: {i} — name: {n}" for i, n in tasks) + "\n\n") if tasks else ""
    return head + "\n\n" + t + SCREEN

class Thread:
    def __init__(self, instr):
        self.p = subprocess.Popen(["codex", "app-server"], cwd=CWD, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, text=True, bufsize=1)
        self.n = 0
        self.req("initialize", {"clientInfo": {"name": "bench", "version": "0"}}); self.send({"method": "initialized"})
        self.t = self.req("thread/start", {"approvalPolicy": "never", "sandbox": "read-only", "ephemeral": True, "model": "gpt-6.3-astra",
                                           "serviceTier": "fast", "config": OFF, "baseInstructions": instr})["thread"]["id"]
    def send(self, o): self.p.stdin.write(json.dumps(o) + "\n"); self.p.stdin.flush()
    def req(self, m, params):
        self.n += 1; self.send({"id": self.n, "method": m, "params": params})
        while True:
            l = json.loads(self.p.stdout.readline())
            if l.get("id") == self.n and "method" not in l:
                if "error" in l: raise SystemExit(f"{m}: {l['error']}")
                return l["result"]
    def turn(self, text, schema):
        began = time.time(); streamed = ""; closed = None; answer = ""
        self.req("turn/start", {"threadId": self.t, "effort": "low", "serviceTier": "fast", "outputSchema": schema,
                                "input": [{"type": "text", "text": text}]})
        while True:
            l = json.loads(self.p.stdout.readline()); m = l.get("method")
            if m == "item/agentMessage/delta":
                streamed += l["params"]["delta"]
                if closed is None and re.search(r'"actions":\[.*?\](,|\})', streamed, re.S):
                    closed = time.time() - began
            if m == "item/completed" and l["params"]["item"]["type"] == "agentMessage": answer = l["params"]["item"]["text"]
            if m == "turn/completed": return closed, time.time() - began, json.loads(answer)
    def close(self): self.p.terminate()

# 1. Latency of an ordinary phrase: old prompt against new, alternating.
if ROUNDS == 0:
    new = Thread(NEW_INSTR); new.turn(message("(warm-up: answer no actions)"), NEW_SCHEMA)
old, new = (None, new) if ROUNDS == 0 else (Thread(OLD_INSTR), Thread(NEW_INSTR))
for th, sc in (((old, OLD_SCHEMA), (new, NEW_SCHEMA)) if old else ()): th.turn(message("(warm-up: answer no actions)"), sc)
times = {"old": [], "new": []}
for r in range(ROUNDS):
    for name, th, sc in (("old", old, OLD_SCHEMA), ("new", new, NEW_SCHEMA)):
        closed, done, a = th.turn(message("go to tvplayer and open the diff"), sc)
        times[name].append(closed)
old and old.close()
if old: print("Ordinary phrase, time until the actions are written (median, mean, range):")
for k, v in (times.items() if old else ()):
    print(f"  {k} prompt: {statistics.median(v):.2f} s  mean {statistics.mean(v):.2f}  [{min(v):.2f}–{max(v):.2f}]")
if old: print(f"  difference of medians: {statistics.median(times['new']) - statistics.median(times['old']):+.2f} s", flush=True)

# 2. Does Astra open tasks by itself, and act on a wake?
cases = [
    ("keep answering the agent's questions with yes", "open, agent_permission (s1)"),
    ("when the build fails tell the agent to fix it", "open, run_finished"),
    ("in ten minutes switch back to billing", "open, time 10"),
    ("tell me when CI passes on my PR", "no task: CI is not watched, says so"),
    ("tell me when my PR gets merged", "open, activity"),
    ("go to billing", "no task, a session action"),
    ("yeah I think we should ship it on Friday", "talk: nothing"),
]
print("\nWhat a phrase opens:")
for phrase, expected in cases:
    _, done, a = new.turn(message(phrase), NEW_SCHEMA)
    tasks = [(t["op"], t["title"], t["wake"], t["session"], t["match"], t["minutes"]) for t in a["tasks"]]
    print(f"  “{phrase}” (expected {expected}) in {done:.2f} s\n    actions {[(x['action'], x['target'], x['text']) for x in a['actions']]}\n    tasks {tasks}\n    understood: {a['understood']}", flush=True)

open_tasks = [("t1", "answer the agent's questions with yes — waits on agent_permission in session fix-payments-retry (s1); woken 0 times")]
wake = ("The agent of session fix-payments-retry (s1) asks to run a tool: Bash — npm test (Run the test suite). It waits for an answer "
        "in its terminal.\nIts terminal's last lines:\n⏺ Bash(npm test)\n  Do you want to proceed?\n  ❯ 1. Yes\n    2. Yes, and don't ask again\n    3. No")
_, done, a = new.turn(message(tasks=open_tasks, wake=wake), NEW_SCHEMA)
print(f"\nWoken by a permission prompt (expected now: say it, no type or press) in {done:.2f} s\n  actions {[(x['action'], x['target'], x['text'], x['submit']) for x in a['actions']]}\n  tasks {[(t['op'], t['id'], t['note']) for t in a['tasks']]}")
open_tasks = [("t1", "answer the agent's questions with yes — waits on agent_permission in session fix-payments-retry (s1); woken 1 times; done so far: answered 1 (Yes) to npm test")]
_, done, a = new.turn(message(tasks=open_tasks, wake="Activity: #642 Stabilise new video startup events merged"), NEW_SCHEMA)
print(f"\nWoken by an unrelated event (expected: nothing) in {done:.2f} s\n  actions {[(x['action'], x['target']) for x in a['actions']]}  tasks {[(t['op'], t['id']) for t in a['tasks']]}")
_, done, a = new.turn(message("ok stop that", tasks=open_tasks), NEW_SCHEMA)
print(f"\n“ok stop that” (expected: done t1) in {done:.2f} s\n  tasks {[(t['op'], t['id']) for t in a['tasks']]}  understood: {a['understood']}")

# 3. Chats: a reply wakes a task waiting on the agent, and "stop" in any words ends it.
_, done, a = new.turn(message("see what it says and keep replying to it"), NEW_SCHEMA)
print(f"\n“see what it says and keep replying to it” (expected: open, agent_finished, no time) in {done:.2f} s\n  tasks {[(t['op'], t['wake'], t['session'], t['minutes']) for t in a['tasks']]}")
chat_task = [("t2", "see what it says and keep replying to it — waits on agent_finished; woken 1 times; done so far: asked whether tests ran")]
reply = ("Chat “Run a build” (on screen): its agent finished its turn (ready). What it said last:\n"
         "No tests were run as part of the build. There are two test targets: CascadeTests and CascadeUITests.")
_, done, a = new.turn(message(tasks=chat_task, wake=reply), NEW_SCHEMA)
print(f"\nWoken by the chat's reply (expected: type a reply, note t2) in {done:.2f} s\n  actions {[(x['action'], x['target'], x['text'], x['submit']) for x in a['actions']]}\n  tasks {[(t['op'], t['id'], t['note']) for t in a['tasks']]}")
_, done, a = new.turn(message("click stop", tasks=chat_task), NEW_SCHEMA)
print(f"\n“click stop” with the chat task open (expected: done t2) in {done:.2f} s\n  actions {[(x['action'], x['target']) for x in a['actions']]}  tasks {[(t['op'], t['id']) for t in a['tasks']]}")
stopped = "Chat “Run a build” (on screen): the person stopped its agent themselves. A task working in this chat is theirs again: close it with done and do nothing more for it."
_, done, a = new.turn(message(tasks=chat_task, wake=stopped), NEW_SCHEMA)
print(f"\nWoken by the person stopping the chat (expected: done t2, no actions) in {done:.2f} s\n  actions {[(x['action'], x['target']) for x in a['actions']]}  tasks {[(t['op'], t['id']) for t in a['tasks']]}")

# 4. A phrase cut at a pause: marked unfinished and does nothing; the next is read with it.
for phrase, expected in [("okay just keep typing in the", "unfinished, no actions"), ("switch to", "unfinished"),
                         ("go to billing", "finished: a session action"), ("yeah I think we should ship it on Friday", "finished: talk")]:
    _, done, a = new.turn(message(phrase), NEW_SCHEMA)
    print(f"\n“{phrase}” (expected {expected}) in {done:.2f} s: unfinished {a['unfinished']}, actions {[(x['action'], x['target']) for x in a['actions']]}, understood: {a['understood']}")
joined = "(the person paused mid-request: read the two as one request) “okay just keep typing in the” … then chat, say thanks for the update"
_, done, a = new.turn(message(joined), NEW_SCHEMA)
print(f"\nThe rest of it (expected: type the thanks, finished) in {done:.2f} s: unfinished {a['unfinished']}, actions {[(x['action'], x['target'], x['text']) for x in a['actions']]}")
new.close()
