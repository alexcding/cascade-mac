"""Run the standalone Mac chat benchmarks in alternating order and show medians."""
import os
from pathlib import Path
import re
import shutil
from statistics import median
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BINS = {"GPUI": ("mac", "chat-bench"), "Rune": ("rune", "rune-chat-bench")}


def measurements(log):
    def value(pattern):
        match = re.search(pattern, log)
        if not match:
            raise ValueError(f"Incomplete run, missing {pattern}")
        return float(match[1])

    rows = re.search(r"rows top start (\d+) highest (\d+) end (\d+)", log)
    if not rows or "following end: true" not in log:
        raise ValueError("The chat did not scroll or follow the stream")
    start, highest, end = map(int, rows.groups())
    if start - highest < 10 or abs(end - start) > 2:
        raise ValueError("The chat did not scroll or follow the stream")
    result = {}
    for phase in ("stream", "scroll"):
        result[f"{phase} CPU ms"] = value(rf"{phase} wall .*\((\d+) ms\)")
        paints = rf"{phase} wall .*\n(?: +ticks: .*\n)? +paints: "
        result[f"{phase} paints"] = value(paints + r"(\d+)")
        result[f"{phase} p95 paint gap ms"] = value(paints + r".* p95 ([\d.]+)")
    if result["scroll paints"] < 540 or result["stream paints"] < 180:
        raise ValueError("Too few paints, check that the windows stayed visible")
    result["switch p50 ms"] = value(r"switch ms .* p50 ([\d.]+)")
    result["peak MiB"] = value(r"mem idle .*peak (\d+) MiB")
    for phase in ("streamed", "scrolled", "idle"):
        result[f"{phase} MiB"] = value(rf"mem {phase} (\d+) MiB")
    return result


def report(runs):
    print(f"{'Median':<26} {'GPUI':>8} {'Rune':>8} {'Change':>9}")
    for key in runs["GPUI"][0]:
        a, b = (median(row[key] for row in runs[name]) for name in BINS)
        change = f"{b/a-1:+.1%}" if a else "n/a"
        print(f"{key:<26} {a:8g} {b:8g} {change:>9}")


def main(before):
    base = "309c49d45e74be565f847ffa397dff35e9d0131e"
    view = "crates/cascade-chat-view"
    archive = before / "original.tar"
    subprocess.run(["git", "archive", "-o", archive, base, view], cwd=ROOT.parent.parent, check=True)
    subprocess.run(["tar", "-xf", archive, "-C", before], check=True)
    mac = before / view / "mac"
    shutil.copyfile(ROOT / "rune/gpui-bench.rs", mac / "bench.rs")
    shutil.copyfile(ROOT / "mac/workload.rs", mac / "workload.rs")
    BINS["GPUI"] = (mac, "chat-bench")
    env = os.environ.copy()
    for key in ("TURNS", "SHOT", "AT", "CARGO_TARGET_DIR"):
        env.pop(key, None)
    cargo = shutil.which("cargo") or Path.home() / ".cargo/bin/cargo"
    for folder, binary in BINS.values():
        subprocess.run([cargo, "build", "--locked", "--release", "--bin", binary],
                       cwd=ROOT / folder, env=env, check=True)
    runs = {name: [] for name in BINS}
    for i in range(3):
        for name in (reversed(BINS) if i % 2 == 0 else BINS):
            folder, binary = BINS[name]
            print(f"\n{name} {i+1}/3", flush=True)
            log = subprocess.check_output([ROOT / folder / "target/release" / binary],
                                          cwd=ROOT, env=env, timeout=90, text=True)
            print(log, flush=True)
            runs[name].append(measurements(log))
    report(runs)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as temp:
        main(Path(temp))
