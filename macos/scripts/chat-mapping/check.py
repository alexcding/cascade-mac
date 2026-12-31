"""What each chat action does in the real CLI, in one table (run through `macos/scripts/check-chat-mapping.sh`).

A terminal session's chat types into the CLI's terminal (`TranscriptChatModel`); this plays the same keys into the real
`claude` and `codex` in a pty, each in a throwaway home against a local mock API (mock.py), so no account is used, and reads
back the CLI's screen and what reached the API. What a row expects is what the app counts on: `AgentProfile.queueKey`,
`AgentDriver.stopGivesBackQueued`, Send's steer, Shift-Tab's next mode (`docs/CHAT-COMMANDS.md`). A ✗ after a CLI
update means the chat no longer maps onto it 1:1.
Usage: check.py [claude|codex]..."""
import json, os, re, shutil, subprocess, sys, tempfile, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from term import Term, requests, ROOT

# Each CLI runs in a home of its own here, never the person's.
WORK = tempfile.mkdtemp(prefix="chat-mapping-")

ESC, BACKTAB = "\x1b", "\x1b[Z"
rows = []


def row(cli, action, keys, expected, seen, ok):
    rows.append((cli, action, keys, expected, seen, "✓" if ok else "✗"))
    print(f"{'✓' if ok else '✗'} {cli}: {action} — {seen}", flush=True)


def start(which, port):
    work = os.path.join(WORK, which)
    shutil.rmtree(work, ignore_errors=True)
    home, folder = os.path.join(work, "home"), os.path.join(work, "project")
    os.makedirs(home); os.makedirs(folder)
    folder = os.path.realpath(folder)
    log = os.path.join(work, "requests.log")
    mock = subprocess.Popen([sys.executable, os.path.join(ROOT, "mock.py"), str(port), log])
    time.sleep(0.5)
    env = {"PATH": os.environ["PATH"], "HOME": home, "TERM": "xterm-256color", "LANG": "en_US.UTF-8", "COLORTERM": "truecolor"}
    if which == "claude":
        key = "sk-ant-api03-" + "m" * 80
        cfg = os.path.join(home, ".claude")
        os.makedirs(cfg)
        json.dump({"hasCompletedOnboarding": True, "theme": "dark", "numStartups": 5, "bypassPermissionsModeAccepted": True,
                   "customApiKeyResponses": {"approved": [key[-20:]], "rejected": []},
                   "projects": {folder: {"hasTrustDialogAccepted": True, "hasCompletedProjectOnboarding": True, "allowedTools": []}}},
                  open(os.path.join(cfg, ".claude.json"), "w"))
        env.update({"CLAUDE_CONFIG_DIR": cfg, "ANTHROPIC_API_KEY": key, "ANTHROPIC_BASE_URL": f"http://127.0.0.1:{port}",
                    "DISABLE_AUTOUPDATER": "1", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "DISABLE_TELEMETRY": "1"})
        argv = ["claude", "--model", "claude-haiku-4-5", "--permission-mode", "default"]
    else:
        codex_home = os.path.join(home, ".codex")
        os.makedirs(codex_home)
        open(os.path.join(codex_home, "config.toml"), "w").write(f'''model = "gpt-mock"
model_provider = "mock"
check_for_update_on_startup = false
[model_providers.mock]
name = "mock"
base_url = "http://127.0.0.1:{port}/v1"
wire_api = "responses"
env_key = "MOCK_API_KEY"
[projects."{folder}"]
trust_level = "trusted"
''')
        env.update({"CODEX_HOME": codex_home, "MOCK_API_KEY": "mock"})
        argv = ["codex", "--no-daemon"]
    return Term(argv, env, folder), mock, log


def got(log, word):
    """The first request whose newest user text has the word, by its time."""
    for r in requests(log):
        if r["users"] and word in r["users"][-1]:
            return r["t"]
    return None


def anywhere(log, word):
    return any(word in u for r in requests(log) for u in r["users"])


def prompt_line(t):
    """The CLI's own input line: what is written there now."""
    found = ""
    for line in t.text().splitlines():
        m = re.match(r"^\s*[❯›>]\s?(.*)$", line)
        if m:
            found = m.group(1).strip()
    return found


def foot(t):
    """The mode as the CLI's foot shows it: Claude's last line, Codex's Plan mode note."""
    lines = [l.strip() for l in t.text().splitlines() if l.strip()]
    last = lines[-1] if lines else ""
    for mode in ("accept edits on", "plan mode on", "manual mode on", "auto mode on", "Plan mode"):
        if mode in last:
            return mode
    return "default"


def working(t):
    s = t.text()
    return "esc to interrupt" in s or "Working" in s or "esc to cancel" in s.lower()


def idle_again(t, log, word, timeout=40):
    """The turn for `word` ended: the mock streamed it and the CLI shows no work."""
    return t.wait(lambda s: "word39" in s and not working(t), timeout, f"the turn of {word} to end")


def check(which, port):
    t, mock, log = start(which, port)
    name = "Claude" if which == "claude" else "Codex"
    queue_key = "\r" if which == "claude" else "\t"
    try:
        ready = t.wait(lambda s: "for shortcuts" in s, 40, "the prompt")
        if not ready:
            print(t.text())
            return
        time.sleep(2)

        # Return at the prompt sends.
        t.send("hello there"); time.sleep(0.3); t.key("\r")
        t.wait(lambda s: got(log, "hello there") is not None, 20, "hello")
        ok = got(log, "hello there") is not None
        row(name, "Send at the prompt", "text + Return", "sent to the model", "sent" if ok else "not sent", ok)
        t.wait(lambda s: "word0" in s and not working(t), 20, "the reply")
        time.sleep(1.5)

        # Shift-Tab: the chat presses it for the CLI's next mode.
        modes = [foot(t)]
        for _ in range(4):
            t.key(BACKTAB); time.sleep(1.2); modes.append(foot(t))
        changed = len(set(modes)) > 1
        row(name, "Shift-Tab (next mode)", "ESC [ Z", "the mode changes, and comes round",
            " → ".join(modes), changed and modes[0] in modes[1:])
        # Back to where it started.
        for _ in range(8):
            if foot(t) == modes[0]:
                break
            t.key(BACKTAB); time.sleep(1.2)

        # A command sent mid-turn goes to the CLI's queue (its queue key), to run once the turn ends.
        t.send("SLOW first"); time.sleep(0.3); t.key("\r")
        t.wait(lambda s: got(log, "SLOW first") is not None, 20, "the slow turn")
        time.sleep(2)
        t.send("then second"); time.sleep(0.3); t.key(queue_key)
        time.sleep(3)
        early = got(log, "then second")
        idle_again(t, log, "first", 40)
        t.wait(lambda s: got(log, "then second") is not None, 30, "the queued one")
        later = got(log, "then second")
        ok = early is None and later is not None
        row(name, "Command mid-turn (queue)", "text + " + ("Return" if queue_key == "\r" else "Tab"),
            "waits for the turn's end, then goes", "went after the turn" if ok else f"early={early is not None} later={later is not None}", ok)
        t.wait(lambda s: not working(t), 40, "idle")
        time.sleep(2)

        # Send mid-turn (steer): Return, which Codex takes into the turn at once (Claude at its next step).
        if which == "codex":
            t.send("SLOW third"); time.sleep(0.3); t.key("\r")
            t.wait(lambda s: got(log, "SLOW third") is not None, 20, "the slow turn")
            began = time.time()
            time.sleep(2)
            t.send("steer fourth"); time.sleep(0.3); t.key("\r")
            t.wait(lambda s: got(log, "steer fourth") is not None, 25, "the steer")
            at = got(log, "steer fourth")
            ok = at is not None and at - began < 15
            row(name, "Send mid-turn (steer)", "text + Return", "goes into the turn at work now",
                f"reached the model {at - began:.1f}s into a 20s turn" if at else "never sent", ok)
            t.wait(lambda s: not working(t), 40, "idle")
            time.sleep(2)

        # Stop with a message queued: the chat's Stop is Escape.
        t.send("SLOW fifth"); time.sleep(0.3); t.key("\r")
        t.wait(lambda s: got(log, "SLOW fifth") is not None, 20, "the slow turn")
        time.sleep(2)
        t.send("queued sixth"); time.sleep(0.3); t.key(queue_key)
        time.sleep(1.5)
        t.key(ESC)
        stopped = t.wait(lambda s: not working(t), 15, "the stop")
        row(name, "Stop mid-turn", "Escape", "the turn stops", "stopped" if stopped else "still working", stopped)
        time.sleep(4)
        back = prompt_line(t)
        sent = anywhere(log, "queued sixth")
        # The drivers' `stopGivesBackQueued`: Codex true, Claude false.
        gives_back = which == "codex"
        ok = (not sent and "queued sixth" in back) if gives_back else (sent and "queued sixth" not in back)
        row(name, "Stop with a queued message", "Escape",
            "queued text back in the input, not sent" if gives_back else "the queued message runs next",
            f"input: {back[:40]!r}, sent: {sent}", ok)
    finally:
        mock.kill()
        t.close()
        # Codex's own app-server for that home, if one was left.
        subprocess.run(["pkill", "-f", os.path.join(WORK, which)], check=False)


if __name__ == "__main__":
    which = sys.argv[1:] or ["claude", "codex"]
    for i, w in enumerate(which):
        check(w, 18100 + i)
    print()
    print("| CLI | Chat action | Keys typed | Expected | Seen | |")
    print("|---|---|---|---|---|---|")
    for r in rows:
        print("| " + " | ".join(r) + " |")
    shutil.rmtree(WORK, ignore_errors=True)
    sys.exit(0 if rows and all(r[-1] == "✓" for r in rows) else 1)
