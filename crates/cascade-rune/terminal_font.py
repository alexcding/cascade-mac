"""Check the installed Han fallback in a real, backend-free Rune window on macOS."""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent
RESERVED = Path("/System/Library/PrivateFrameworks/FontServices.framework/Versions/A/Resources/Reserved/PingFangUI.ttc")


def inspect(pid):
    result = subprocess.run(["vmmap", "-wide", str(pid)], capture_output=True, text=True)
    output = result.stdout
    # Launch Services may still have the process suspended on the first sample.
    if "launched-suspended" in output + result.stderr:
        return False
    if result.returncode:
        sys.exit(result.stderr.strip() or "Could not inspect the preview with vmmap.")
    if "Physical footprint:" not in output or "DefaultMallocZone" not in output:
        return False
    # A mapping of a font is cheap. Flag a separate writable allocation
    # matching the collection, allowing a VM page of allocator overhead.
    if RESERVED.is_file():
        size = RESERVED.stat().st_size
        blocks = re.findall(r"^(?:Malloc Large|MALLOC_LARGE)\s+([0-9a-f]+)-([0-9a-f]+)", output, re.M)
        for start, end in blocks:
            if 0 <= int(end, 16) - int(start, 16) - size < 2 * os.sysconf("SC_PAGE_SIZE"):
                sys.exit("Found a private allocation the size of PingFangUI.ttc")
    return any(line.startswith("mapped file") and line.rstrip().endswith("/PingFang.ttc")
               for line in output.splitlines())


def main():
    if sys.platform != "darwin":
        sys.exit("This check uses macOS vmmap.")
    subprocess.run(["cargo", "build", "--locked"], check=True, cwd=ROOT)
    with tempfile.TemporaryDirectory(prefix="cascade-font-") as root:
        env = dict(os.environ, HOME=root, CASCADE_DATA_DIR=root, CASCADE_RUNE_PREVIEW="terminal-switch")
        # Only the debug binary supports the backend-free preview.
        with subprocess.Popen([ROOT / "target/debug/cascade-rune"], cwd=ROOT, env=env) as app:
            try:
                for _ in range(12):
                    time.sleep(1)
                    if app.poll() is not None:
                        sys.exit("The terminal preview stopped.")
                    if inspect(app.pid):
                        time.sleep(2)
                        if inspect(app.pid):
                            print("Public PingFang mapping verified with six terminal fixtures.")
                            return
                sys.exit("No public PingFang mapping. Check the preferred Han language and installed fonts.")
            finally:
                if app.poll() is None:
                    app.terminate()


if __name__ == "__main__":
    main()
