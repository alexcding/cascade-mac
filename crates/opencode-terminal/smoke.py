"""Isolated OpenCode service test. Only launches shells in a private temporary directory."""
import base64, json, os, socket, subprocess, sys, tempfile, time
from pathlib import Path

with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
    path = tmp + "/probe.sock"
    daemon = subprocess.Popen([sys.argv[1], tmp + "/data"], env=dict(os.environ, CASCADE_PTYD_SOCK=path, HOME=tmp, NO_COLOR="1"))
    try:
        for _ in range(100):
            if os.path.exists(path):
                break
            time.sleep(.05)
        sock = socket.socket(socket.AF_UNIX)
        sock.settimeout(5)
        sock.connect(path)
        wire = sock.makefile("rb")
        events = []
        def call(op, **fields):
            sock.sendall(json.dumps(dict(id=1, op=op, **fields)).encode() + b"\n")
            while True:
                msg = json.loads(wire.readline())
                if "ev" in msg:
                    events.append(msg)
                    continue
                assert "ok" in msg, msg
                return msg["ok"]
        assert call("hello")["snapshotRevision"] == "opencode-pty-9-vt"
        ids = []
        for n in range(6):
            info = call("create", opts=dict(cwd=tmp, shell="/bin/sh", paired=True, pairKey=str(n)))
            ids.append(info["id"])
        assert len(call("list")) == 6
        term = ids[0]
        time.sleep(.5)
        assert call("foreground", term=term)["atShell"]
        def checkpoint():
            hdr = call("snapshotBegin", term=term)
            chunk = call("snapshotRead", token=hdr["token"], offset=0)
            call("snapshotEnd", token=hdr["token"])
            data = base64.b64decode(chunk["bytes"])
            assert len(data) == hdr["size"]
            return data
        checkpoint()
        call("write", term=term, data="""printf 'color-%s-%s-%s\\n' "$TERM" "$COLORTERM" "${NO_COLOR-unset}"\r""")
        color = "color-xterm-256color-truecolor-unset"
        for _ in range(50):
            if color in call("activeText", term=term):
                break
            time.sleep(.05)
        assert color in call("activeText", term=term)
        call("resize", term=term, cols=120, rows=35)
        call("write", term=term, data="printf 'ok-%s-%s\\n' 123 \"$CASCADE_RUN_ID\"\r")
        marker = "ok-123-" + term
        for _ in range(50):
            if marker in call("activeText", term=term):
                break
            time.sleep(.05)
        assert marker in call("activeText", term=term)
        foreground = call("foreground", term=term)
        try:
            call("write", term=term, data="never", foregroundPgid=foreground["pgid"] + 100000)
        except AssertionError as refused:
            assert "foreground" in str(refused)
        else:
            raise AssertionError("keys for a program that is not there were written")
        screen = call("activeScreen", term=term)
        assert not any("never" in line for line in screen["lines"])
        assert any(marker in line for line in screen["lines"]) and screen["cols"] == 120
        assert 0 <= screen["cursorY"] < 35 and 0 <= screen["cursorX"] < 120
        time.sleep(.1)
        assert marker.encode() in checkpoint()
        assert b"ok-123-" in b"".join(base64.b64decode(e["bytes"]) for e in events if e["ev"]=="data")
        assert any(e["ev"] == "resize" for e in events)
        assert call("killAll") == 6
        assert not call("list")
        print("6 shells, foreground, resize, input, events, checkpoint, cleanup passed")
    finally:
        daemon.terminate()
        daemon.wait(timeout=5)
