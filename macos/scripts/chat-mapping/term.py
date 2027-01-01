"""A real CLI in a pty, its screen read as a terminal would draw it."""
import os, pty, select, signal, subprocess, threading, time, json
import pyte

ROOT = os.path.dirname(os.path.abspath(__file__))


class Term:
    def __init__(self, argv, env, cwd, cols=120, rows=40):
        self.screen = pyte.Screen(cols, rows)
        self.stream = pyte.ByteStream(self.screen)
        master, slave = pty.openpty()
        import fcntl, struct, termios
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        self.proc = subprocess.Popen(argv, stdin=slave, stdout=slave, stderr=slave, env=env, cwd=cwd, start_new_session=True)
        os.close(slave)
        self.fd = master
        self.lock = threading.Lock()
        self.alive = True
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        while self.alive:
            r, _, _ = select.select([self.fd], [], [], 0.1)
            if not r:
                if self.proc.poll() is not None:
                    break
                continue
            try:
                data = os.read(self.fd, 65536)
            except OSError:
                break
            if not data:
                break
            # Answer the terminal queries a TUI waits on (cursor position, device attributes).
            if b"\x1b[6n" in data:
                os.write(self.fd, b"\x1b[1;1R")
            if b"\x1b[c" in data or b"\x1b[0c" in data:
                os.write(self.fd, b"\x1b[?62;22c")
            with self.lock:
                self.stream.feed(data)
        self.alive = False

    def text(self):
        with self.lock:
            return "\n".join(line.rstrip() for line in self.screen.display)

    def send(self, data, pace=0.04):
        if isinstance(data, str):
            data = data.encode()
        for i in range(0, len(data), 8):
            os.write(self.fd, data[i:i + 8])
            time.sleep(pace)

    def key(self, data):
        os.write(self.fd, data.encode() if isinstance(data, str) else data)

    def wait(self, pred, timeout=30, what=""):
        end = time.time() + timeout
        while time.time() < end:
            if pred(self.text()):
                return True
            time.sleep(0.1)
        print(f"!! timed out waiting for {what}")
        return False

    def close(self):
        try:
            os.killpg(self.proc.pid, signal.SIGHUP)
        except (ProcessLookupError, PermissionError):
            pass
        end = time.time() + 5
        while self.proc.poll() is None and time.time() < end:
            time.sleep(0.1)
        if self.proc.poll() is None:
            try:
                os.killpg(self.proc.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                self.proc.kill()
        self.alive = False


def requests(log):
    if not os.path.exists(log):
        return []
    return [json.loads(l) for l in open(log)]
