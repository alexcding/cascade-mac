"""Summarize complete, viewport-matched native runs."""
from pathlib import Path
from statistics import median
import sys


def read(log):
    lines = log.read_text().splitlines()
    values = {}
    for line in lines:
        fields = line.replace("gap_ms ", "").split()
        if fields and fields[0] in {"wall", "presented", "scroll_median", "idle"}:
            values.update(zip(fields[::2], map(float, fields[1::2])))
    if values["presented"] < 540:
        raise ValueError(f"Too few presented frames in {log}")
    return next(line for line in lines if line.startswith("viewport")), values


def report(folder):
    views = set()
    groups = []
    for name in ("gpui", "rune"):
        runs = []
        for log in sorted(folder.glob(f"{name}.[1-9]")):
            view, run = read(log)
            views.add(view)
            runs.append(run)
        groups.append(runs)
    if len(views) != 1 or len(groups[0]) != len(groups[1]) or not groups[0]:
        raise ValueError("Need matched runs at the same size and scale")
    print(f"{'Median':<23} {'GPUI':>9} {'Rune':>9} {'Change':>9}")
    for key in ("fps", "p95", "p99", "over25", "cpu_ms", "scroll_median", "scroll_max", "idle"):
        a, b = [median(run[key] for run in group) for group in groups]
        change = f"{b / a - 1:+.1%}" if a else "n/a"
        print(f"{key:<23} {a:9.2f} {b:9.2f} {change:>9}")


if __name__ == "__main__":
    report(Path(sys.argv[1]))
