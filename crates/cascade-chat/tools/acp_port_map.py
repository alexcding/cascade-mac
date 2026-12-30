"""Print the proposed native port map from the two unpacked upstream source trees."""
import argparse
import hashlib
import json
import re
import sys
from pathlib import Path


def rust_name(part):
    # Keep acronym boundaries, e.g. ACPSessionConnection -> acp_session_connection.
    part = re.sub(r"([A-Z]+)([A-Z][a-z])", r"\1_\2", part)
    return re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", part).replace("-", "_").lower()


def modules(root, agent, package):
    metadata = json.loads((root / "package.json").read_text())
    if metadata["name"] != "@agentclientprotocol/" + package:
        raise ValueError(f"expected {package} under {root}")
    print(f"{package} {metadata['version']}", file=sys.stderr)
    src = root / "src"
    count = 0
    for path in sorted(src.rglob("*")):
        rel = path.relative_to(src)
        if not path.is_file() or rel.parts[0] in ("tests", "__tests__"):
            continue
        if agent == "codex" and rel.parts[0] == "app-server":
            continue  # Generated protocol types are tracked as one schema dependency.
        if path.suffix != ".ts":
            raise ValueError(f"unclassified source file {path}")
        target = Path(*(rust_name(part) for part in rel.with_suffix("").parts))
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        yield f"{package}/src/{rel}", f"src/provider/acp/ports/{agent}/{target}.rs", digest
        count += 1
    if not count:
        raise ValueError(f"no sources found under {src}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("claude", type=Path)
    parser.add_argument("codex", type=Path)
    args = parser.parse_args()
    rows = [*modules(args.claude, "claude", "claude-agent-acp"),
            *modules(args.codex, "codex", "codex-acp")]
    if len({row[1].casefold() for row in rows}) != len(rows):
        raise ValueError("two source files map to one Rust path")
    print("upstream\tproposed_rust_path\tsource_sha256")
    for row in sorted(rows):
        print(*row, sep="\t")


if __name__ == "__main__":
    main()
