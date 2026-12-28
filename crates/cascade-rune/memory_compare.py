"""Read physical footprints of isolated Cascade demos. Never start or stop apps."""
import argparse
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
import os
import re
import statistics
import subprocess
import time


def process_tree():
    children = defaultdict(list)
    rows = subprocess.check_output(["ps", "-axo", "pid=,ppid="], text=True)
    for row in rows.splitlines():
        pid, parent = map(int, row.split())
        children[parent].append(pid)
    return children


def group(children, app, helper):
    """A PTY service may be a child of the app or started independently."""
    if app == helper or len(children.get(helper, [])) != 6:
        raise ValueError("Expected a separate PTY helper with exactly six shells")
    ordered = [app, helper]
    seen = set(ordered)
    for pid in ordered:
        for child in sorted(children.get(pid, [])):
            if child not in seen:
                ordered.append(child)
                seen.add(child)
    if len(ordered) != 14 or any(len(children.get(sh, [])) != 1 for sh in children[helper]):
        raise ValueError("Expected one app, one helper, six shells and six mock CLI children")
    return tuple(ordered)


def footprint(pid):
    result = subprocess.run(
        ["vmmap", "-summary", str(pid)], capture_output=True, text=True,
        env=dict(os.environ, LC_ALL="C"), check=True,
    )
    match = re.search(r"Physical footprint:\s*([0-9.]+)([KMGT])", result.stdout)
    if not match:
        raise ValueError(f"Physical footprint unavailable for PID {pid}")
    return float(match[1]) * {"K": 1 / 1024, "M": 1, "G": 1024, "T": 1024**2}[match[2]]


def measure(demos):
    tree = process_tree()
    groups = {label: group(tree, *pair) for label, pair in demos.items()}
    pids = [pid for ids in groups.values() for pid in ids]
    if len(set(pids)) != len(pids):
        raise ValueError("The two demos share a process")
    samples = defaultdict(list)
    with ThreadPoolExecutor(max_workers=4) as workers:
        for sample in range(3):
            if sample:
                time.sleep(2)
            values = dict(zip(pids, workers.map(footprint, pids)))
            tree = process_tree()
            for label, ids in groups.items():
                if group(tree, *demos[label]) != ids:
                    raise ValueError(f"{label} process tree changed during measurement")
                app, helper, *rest = (values[pid] for pid in ids)
                samples[label].append((app, helper, sum(rest), app + helper + sum(rest)))
    return {name: [statistics.median(column) for column in zip(*rows)]
            for name, rows in samples.items()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for flag in ("--rune", "--native"):
        parser.add_argument(flag, nargs=2, type=int, metavar=("APP_PID", "PTY_PID"))
    args = parser.parse_args()
    demos = {k: v for k, v in (("Rune", args.rune), ("Native", args.native)) if v}
    if not demos or any(pid <= 0 for pair in demos.values() for pid in pair):
        parser.error("Supply at least one demo with positive app and PTY process IDs")
    results = measure(demos)
    print("Median MiB     App      PTY   Shells + CLIs     Total")
    for name, (app, helper, children, total) in results.items():
        print(f"{name:<10} {app:7.1f} {helper:8.1f} {children:15.1f} {total:9.1f}")


if __name__ == "__main__":
    main()
