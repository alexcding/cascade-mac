"""Compare a directly selected terminal with the same frame after rapid sidebar clicks."""
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parent
BINARY = ROOT / "target" / "debug" / ("cascade-rune.exe" if sys.platform == "win32" else "cascade-rune")


def render(dest, size, theme, scale, order, suffix):
    target = order[-1]
    # Scroll only the sidebar at the minimum window height. Keep pointer and
    # mouse-up times identical between the two frames, including hover motion.
    steps = []
    if size == "760x480":
        steps.append(dict(t=0.05, type="wheel", x=130, y=320, dy=-300))
        # Above the interactive title, clear of both the sidebar and its hover animation.
        steps.append(dict(t=0.1, type="move", x=310, y=4))
    for i, n in enumerate(order):
        steps.append(dict(t=0.52 - (len(order) - i - 1) * 0.04, type="click",
                          hold=0.01, key=f'nav-Task("session-{n}")'))
    prefix = dest / f"{target}-{suffix}"
    script = prefix.with_suffix(".json")
    script.write_text(json.dumps(steps))
    tree = prefix.with_suffix(".tree.json")
    image = prefix.with_suffix(".png")
    result = subprocess.run([BINARY, "--scene", "terminal-switch", "--size", size,
                             "--theme", theme, "--scale", scale, "--script", script,
                             "--at", "0.55", "--tree", tree, "--snap", image],
                            cwd=ROOT, capture_output=True, text=True)
    if result.returncode:
        sys.exit(result.stderr)
    nodes = json.loads(tree.read_text())["elements"]
    grid, = (node for node in nodes if node["role"] == "terminal")
    rows = [node["text"] for node in nodes if node["path"].startswith(grid["path"]) and node.get("text")]
    if not rows or rows[-1].strip() != f"session-{target} >":
        sys.exit(f"{prefix} has the wrong prompt: {rows[-1:]}")
    return image.read_bytes()


if __name__ == "__main__":
    subprocess.run(["cargo", "build", "--locked"], cwd=ROOT, check=True)
    for size, theme, scale in [("1000x680", "light", "2"), ("760x480", "dark", "1"), ("1360x780", "light", "1")]:
        dest = ROOT / "target" / "terminal-switch" / size
        dest.mkdir(exist_ok=True, parents=True)
        for target in range(1, 7):
            order = list(range(target+1, 7)) + list(range(1, target+1))
            direct = render(dest, size, theme, scale, [target], "direct")
            quick = render(dest, size, theme, scale, order, "rapid")
            if direct != quick:
                sys.exit(f"Different rendered frames for session {target} at {size}. Check {dest}")
        print(f"{size} {theme} {scale}x: all six PNG pairs match", flush=True)
