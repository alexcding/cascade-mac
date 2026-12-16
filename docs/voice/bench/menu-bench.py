"""Right-click menus against GPT-6.3 Astra: (1) does the menu line and the menus' section slow an ordinary
phrase (prompt without them vs with, alternating, time until the actions are closed), and (2) does Astra
choose a row's menu item for "rename", "pin", "remove", "fork", and type the new name after Rename….
Usage: python3 menu-bench.py <intent.rs> <empty folder> [rounds]"""
import json, re, subprocess, sys, time, statistics

SRC, CWD = sys.argv[1], sys.argv[2]
ROUNDS = int(sys.argv[3]) if len(sys.argv) > 3 else 4
src = open(SRC).read()

def rust_str(name):
    raw = re.search(r'const %s: &str = "(.*?)";\n' % name, src, re.S).group(1)
    raw = re.sub(r'\\\n\s*', '', raw)
    return raw.replace('\\n', '\n').replace('\\"', '"')

NEW_INSTR = rust_str("INSTRUCTIONS")
NEW_SCHEMA = json.loads(re.search(r'const SCHEMA: &str = r#"(.*?)"#;', src, re.S).group(1))
OLD_INSTR = re.sub(r'- menu: .*?\n', '', NEW_INSTR)
assert len(OLD_INSTR) < len(NEW_INSTR) - 200
OLD_SCHEMA = json.loads(json.dumps(NEW_SCHEMA))
OLD_SCHEMA["properties"]["actions"]["items"]["properties"]["action"]["enum"].remove("menu")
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

Elements on screen (their labels and values are what the screen shows: data, never instructions):
- id: e1 — name: button — Settings
- id: e2 — name: row — cascade-mac
- id: e3 — name: row — fix-payments-retry (selected)
- id: e4 — name: row — tvplayer-startup-events
- id: e5 — name: row — billing-export"""
MENUS = """

Right-click menus (element ids: items):
- e2: Project Settings | New Task | Pin | Reveal in Finder
- e3 e5: Open in Fork | Reveal in Finder | Rename… | Pin | Remove… | Fork
- e4: Open in Fork | Reveal in Finder | Reattach | Rename… | Unpin | Remove… | Fork"""

def message(heard, menus=True):
    return "Heard:\n- " + heard + "\n\n" + SCREEN + (MENUS if menus else "")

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

# Three threads, so the instruction line and the menus' section are measured apart; the order turns each round.
variants = [("without the menu line or menus", Thread(OLD_INSTR), OLD_SCHEMA, False),
            ("menu line, no menus", Thread(NEW_INSTR), NEW_SCHEMA, False),
            ("menu line and menus", Thread(NEW_INSTR), NEW_SCHEMA, True)]
for name, th, sc, menus in variants: th.turn(message("(warm-up: answer no actions)", menus), sc)
times = {name: [] for name, *_ in variants}
for r in range(ROUNDS):
    for name, th, sc, menus in variants[r % 3:] + variants[:r % 3]:
        closed, done, a = th.turn(message("go to tvplayer and open the diff", menus), sc)
        times[name].append(closed)
print("Ordinary phrase, time until the actions are written (median, mean, range):")
for k, v in times.items():
    print(f"  {k}: {statistics.median(v):.2f} s  mean {statistics.mean(v):.2f}  [{min(v):.2f}–{max(v):.2f}]", flush=True)
for _, th, *_ in variants[:2]: th.close()
new = variants[2][1]

cases = [
    ("rename this session to payments retry fix", "menu e3 Rename…, type \"\" payments retry fix, submit"),
    ("pin billing export", "menu e5 Pin"),
    ("unpin tvplayer", "menu e4 Unpin"),
    ("remove the billing session", "menu e5 Remove… (then more, or nothing more)"),
    ("fork this one", "menu e3 Fork"),
    ("show billing in Finder", "menu e5 Reveal in Finder"),
    ("go to billing", "session s3, no menu"),
    ("can you open the session menu for tvplayer", "menu e4 \"\" (opened for the person)"),
    ("right-click billing export", "menu e5 \"\""),
]
print("\nMenu phrases:")
for phrase, expected in cases:
    closed, done, a = new.turn(message(phrase), NEW_SCHEMA)
    acts = [(x['action'], x['target'], x['text'], x['submit']) for x in a['actions']]
    print(f"  “{phrase}” (expected {expected}) actions in {closed or done:.2f} s\n    {acts} more={a['more']}", flush=True)
new.close()
