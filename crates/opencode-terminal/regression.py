"""Exercise Cascade's socket adapter with isolated, real PTYs on macOS."""
import json
import os
from pathlib import Path
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import closing, suppress


def wait_for(check, timeout=5):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if result := check():
            return result
        time.sleep(0.02)
    raise AssertionError(f"timed out waiting for {check}")


class Client:
    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(8)
        self.sock.connect(str(path))
        self.wire = self.sock.makefile("rb")

    def close(self):
        self.wire.close()
        self.sock.close()

    def call(self, op, **fields):
        self.sock.sendall(json.dumps(dict(id=1, op=op, **fields)).encode() + b"\n")
        while True:
            msg = json.loads(self.wire.readline())
            if "ev" in msg:
                continue
            if "ok" not in msg:
                raise RuntimeError(msg.get("err") or msg["code"])
            return msg["ok"]

    def create(self, tmp):
        return self.call("create", opts=dict(cwd=str(tmp), shell="/bin/sh", paired=True))["id"]


def login_arguments(tmp, control):
    # Stand in for the login shell so a test can never start a real agent.
    script = tmp / "capture-shell"
    script.write_text("#!/bin/sh\nprintf '%s\\0' \"$@\" > argv\n")
    script.chmod(0o700)
    prompt = "hello 'quoted' $(touch must-not-exist)\nsecond line"
    args = ["codex", "--", prompt]
    control.call("create", opts=dict(cwd=str(tmp), shell=str(script), loginArgv=args))
    expected = ["-l", "-i", "-c", 'exec "$@"', "cascade", *args, ""]
    wait_for(lambda: (tmp / "argv").exists() and (tmp / "argv").read_text().split("\0") == expected)
    assert not (tmp / "must-not-exist").exists()
    print("login arguments preserve literal prompts")


def theme_queries(tmp, control):
    # Query immediately on startup, then ask for live color scheme reports.
    script = tmp / "theme-probe"
    script.write_text(r"""#!/usr/bin/python3
import os, tty
from pathlib import Path
tty.setraw(0)
def read_until(suffix):
    data = b""
    while not data.endswith(suffix):
        data += os.read(0, 1024)
    return data
os.write(1, b"\x1b]10;?\x07\x1b]11;?\x07\x1b]4;1;?\x07\x1b[?996n")
Path("initial").write_bytes(read_until(b"n"))
assert read_until(b"!") == b"!"
os.write(1, b"\x1b[?2031h\x1b[?996n")
Path("subscribed").write_bytes(read_until(b"n"))
report = read_until(b"n")
os.write(1, b"\x1b]11;?\x07")
Path("updated").write_bytes(report + read_until(b"\x07"))
""")
    script.chmod(0o700)
    light = dict(dark=False, colors=[0x262626, 0xffffff, 0x262626, 0, 0xd12f1b] + [0] * 14)
    dark = dict(dark=True, colors=[0xffffff, 0x212121, 0xffffff] + [0] * 16)
    term = control.call("create", opts=dict(cwd=str(tmp), shell=str(script), theme=light))["id"]

    def result(name):
        path = tmp / name
        return wait_for(lambda: path.exists() and path.read_bytes())

    assert result("initial") == (b"\x1b]10;rgb:2626/2626/2626\x07\x1b]11;rgb:ffff/ffff/ffff\x07"
                                 b"\x1b]4;1;rgb:d1d1/2f2f/1b1b\x07\x1b[?997;2n")
    control.call("theme", term=term, theme=dark)
    control.call("write", term=term, data="!")
    assert result("subscribed") == b"\x1b[?997;1n"
    control.call("theme", term=term, theme=dark)
    control.call("theme", term=term, theme=light)
    assert result("updated") == b"\x1b[?997;2n\x1b]11;rgb:ffff/ffff/ffff\x07"
    print("startup colors, live theme queries and opt-in scheme notifications")


def independent_input(path, tmp, control, term):
    blocked = control.create(tmp)
    control.call("write", term=blocked, data="stty -echo -icanon; sleep 4; cat >/dev/null\r")
    wait_for(lambda: control.call("foreground", term=blocked)["process"] == "sleep")
    # Send individually valid requests. Never acknowledge a queue's worth of
    # bytes while the foreground job is asleep and no process drains input.
    started = threading.Event()
    result = []

    def flood():
        with closing(Client(path)) as sender:
            started.set()
            for i in range(32):
                try:
                    sender.call("write", term=blocked, data="x" * 65536)
                except RuntimeError as error:
                    result.append((i * 65536, str(error)))
                    return

    producer = threading.Thread(target=flood, daemon=True)
    producer.start()
    assert started.wait(1)
    time.sleep(0.2)
    assert producer.is_alive()
    start = time.monotonic()
    assert term in {s["id"] for s in control.call("list") if s["hasContext"]}
    control.call("write", term=term, data="touch responsive\r")
    wait_for((tmp / "responsive").exists, timeout=1)
    assert time.monotonic() - start < 1
    producer.join(6)
    assert result and result[0][0] <= 1024 * 1024 and "stalled" in result[0][1], result
    print("blocked input fails without false acknowledgements, second shell stays responsive")


def checked_input(path, tmp, control, delay, expected):
    term = control.create(tmp)
    capture = tmp / f"capture-{delay}"
    command = f"stty -echo -icanon; sleep {delay}; cat >{capture.name}\r"
    control.call("write", term=term, data=command)
    wait_for(lambda: control.call("foreground", term=term)["process"] == "sleep")
    group = control.call("foreground", term=term)["pgid"]
    def compete():
        time.sleep(0.25)
        with closing(Client(path)) as other:
            before = time.monotonic()
            try:
                other.call("write", term=term, data="\r")
            except RuntimeError as exc:
                assert str(exc) == "inputBusy"
                assert time.monotonic() - before < 0.5
                refused.set()

    refused = threading.Event()
    competitor = threading.Thread(target=compete)
    competitor.start()
    # The first process never consumes input. The next reads everything.
    start = time.monotonic()
    for data, error in [("x" * 65536 + "END", expected), ("\r", "no matching submission")]:
        try:
            control.call("write", term=term, data=data, agentPgid=group)
        except RuntimeError as exc:
            assert error in str(exc), exc
        else:
            raise AssertionError("acknowledged an undelivered submission")
    assert time.monotonic() - start < 2.8
    competitor.join(3)
    assert refused.is_set(), "competing Return waited for the paste or was accepted"
    wait_for(capture.exists)
    control.call("write", term=term, data="!")
    wait_for(lambda: capture.read_bytes().endswith(b"!"))
    # The kernel can retain an already accepted prefix. No delayed suffix
    # or Return may follow it, and the next ordinary key must get through.
    received = capture.read_bytes()
    assert len(received) < 65536 and received[:-1].strip(b"x") == b""
    print(f"{expected}, no queued suffix or Return reached the next process")


def natural_exit(path, tmp, control, pid):
    def threads():
        return len(subprocess.check_output(["ps", "-M", "-p", str(pid)]).splitlines()) - 1

    baseline = threads()
    terms = [control.create(tmp) for _ in range(8)]
    with closing(Client(path)) as viewer:
        header = viewer.call("snapshotBegin", term=terms[0])
        viewer.call("snapshotEnd", token=header["token"])
        for term in terms:
            control.call("write", term=term, data="yes abcd | head -n 20000; exit 7\r")
        while True:
            event = json.loads(viewer.wire.readline())
            if event["ev"] == "exit":
                assert event["exitCode"] == 7
                break
    # No list request or new shell may be needed to reclaim the workers.
    wait_for(lambda: threads() <= baseline)
    for term in terms:
        assert not control.call("kill", term=term)
    print(f"8 exited shells released without listing, helper back to {baseline} threads")


def concurrent_stop(path, tmp, control):
    term = control.create(tmp)
    control.call("write", term=term, data="trap '' HUP; exec /bin/sleep 20\r")
    pid = wait_for(lambda: (fg := control.call("foreground", term=term))["process"] == "sleep" and fg["pgid"])
    stopped = []

    def stop():
        with closing(Client(path)) as other:
            stopped.append(other.call("kill", term=term))

    first = threading.Thread(target=stop)
    first.start()
    time.sleep(0.2)
    os.kill(pid, 0)
    assert term in {s["id"] for s in control.call("list")}
    assert control.call("kill", term=term)
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        pass
    else:
        raise AssertionError("second stop returned before the child exited")
    first.join(5)
    assert stopped == [True]
    print("overlapping stops wait for the same child")


def concurrent_quit(tmp, control):
    terms = [control.create(tmp) for _ in range(3)]
    for term in terms:
        control.call("write", term=term, data="trap '' HUP; exec /bin/sleep 20\r")
    for term in terms:
        wait_for(lambda: control.call("foreground", term=term)["process"] == "sleep")
    start = time.monotonic()
    assert control.call("killAll") == len(terms)
    elapsed = time.monotonic() - start
    assert elapsed < 5, elapsed
    assert control.call("list") == []
    print(f"3 shells ignoring SIGHUP stopped in {elapsed:.2f}s")


def stalled_reader(path, tmp, control):
    term = control.create(tmp)
    with closing(Client(path)) as slow:
        header = slow.call("snapshotBegin", term=term)
        slow.call("snapshotEnd", token=header["token"])
        control.call("write", term=term, data="yes abcde | head -n 45000; touch drained\r")
        wait_for((tmp / "drained").exists)
        time.sleep(6)
        slow.sock.settimeout(1)
        # A partial final frame is allowed, but continuing the feed isn't.
        assert slow.wire.read()
    with closing(Client(path)) as fresh:
        header = fresh.call("snapshotBegin", term=term)
        fresh.call("snapshotEnd", token=header["token"])
        assert "abcde" in fresh.call("activeText", term=term)
    print("a stalled feed disconnects and a new client can recover")


def run(executable):
    with tempfile.TemporaryDirectory(dir="/tmp") as directory:
        tmp = Path(directory)
        path = tmp / "daemon.sock"
        # A short-lived parent stands in for the app doing a self-relaunch.
        launcher = subprocess.Popen(
            [sys.executable, "-c",
             "import subprocess, sys; subprocess.Popen(sys.argv[1:], stdin=subprocess.DEVNULL); sys.stdin.read()",
             executable, str(tmp / "data")],
            stdin=subprocess.PIPE,
            env=dict(os.environ, CASCADE_PTYD_SOCK=str(path), HOME=directory),
            umask=0o022,
        )
        pid = None
        try:
            wait_for(path.exists)
            with closing(Client(path)) as app:
                pid = app.call("hello")["pid"]
                term = app.create(tmp)
            launcher.communicate(timeout=3)
            time.sleep(1.3)
            with closing(Client(path)) as control:
                assert control.call("hello")["pid"] == pid
                assert [s["id"] for s in control.call("list")] == [term]
                control.call("write", term=term, data="touch probe\r")
                wait_for((tmp / "probe").exists)
                assert stat.S_IMODE((tmp / "probe").stat().st_mode) == 0o644
                for private in (path, path.with_suffix(".lock")):
                    assert private.stat().st_mode & 0o077 == 0
                print("shell survives launcher exit and inherits its umask, socket stays private")
                for bad in [tmp / "missing", tmp / "probe"]:
                    try:
                        control.create(bad)
                    except RuntimeError as error:
                        assert "working directory" in str(error)
                    else:
                        raise AssertionError("shell started outside the requested directory")
                print("missing worktrees and regular files rejected")
                login_arguments(tmp, control)
                theme_queries(tmp, control)
                natural_exit(path, tmp, control, pid)
                checked_input(path, tmp, control, 1, "no longer in the foreground")
                checked_input(path, tmp, control, 3, "submission stalled")
                independent_input(path, tmp, control, term)
                stalled_reader(path, tmp, control)
                control.call("killAll")
                assert control.call("list") == []
                concurrent_stop(path, tmp, control)
                concurrent_quit(tmp, control)
                if "--idle" in sys.argv:
                    detached = control.create(tmp)
                    control.call("write", term=detached, data="sleep 32; touch detached-finished; exit\r")
            if "--idle" in sys.argv:
                wait_for((tmp / "detached-finished").exists, timeout=38)
                assert path.exists()
                wait_for(lambda: not path.exists(), timeout=36)
                pid = None
                print("detached shell survives idle period, helper retires after the shell exits")
        finally:
            if launcher.poll() is None:
                launcher.communicate(timeout=3)
            if pid is not None:
                with suppress(OSError, RuntimeError, ValueError):
                    with closing(Client(path)) as cleanup:
                        cleanup.call("killAll")
                with suppress(ProcessLookupError):
                    os.kill(pid, signal.SIGTERM)


if __name__ == "__main__":
    run(sys.argv[1])
