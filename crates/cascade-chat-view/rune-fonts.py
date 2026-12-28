"""Build a Cargo path override for just the pinned Rune font loader.

Keep the upstream checkout read-only. The override is shared by simulator and
device builds and replaced atomically when the patch or Rune revision changes.
"""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def manifest(package):
    # The original manifest inherits the Rune workspace's dependency versions
    # and feature defaults. Recreate those here so Cargo sees the same graph.
    result = Path(package["manifest_path"]).read_text()
    result += '\n[workspace]\n[workspace.package]\nedition = "2024"\n[workspace.lints]\n[workspace.dependencies]\n'
    for dep in package["dependencies"]:
        source = dep["source"]
        if source == package["source"]:
            url, rev = source[4:].split("#")
            defaults = json.dumps(dep["uses_default_features"])
            value = f'{{ git = "{url.split("?")[0]}", rev = "{rev}", default-features = {defaults} }}'
        else:
            value = json.dumps(dep["req"])
        result += f'{dep["name"]} = {value}\n'
    return result


def prepare(target, build):
    metadata = subprocess.check_output([
        "cargo", "metadata", "--format-version", "1", "--locked", "--filter-platform", target,
    ])
    package, = (p for p in json.loads(metadata)["packages"] if p["name"] == "rune-text-fonts")
    source = Path(package["manifest_path"]).parent
    patch = Path(__file__).with_suffix(".patch").read_bytes()
    toml = manifest(package)
    key = hashlib.sha256(toml.encode() + patch).hexdigest()[:20]
    output = build / ("rune-fonts-" + key)
    if not output.is_dir():
        build.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=build) as tmp:
            folder = Path(tmp) / "rune-text-fonts"
            shutil.copytree(source, folder)
            (folder / "Cargo.toml").write_text(toml)
            subprocess.run(["patch", "-s", "-f", "-p1"], input=patch, cwd=folder, check=True)
            try:
                folder.rename(output)
            except OSError:
                if not output.is_dir():
                    raise
    return "paths = [" + json.dumps(str(output), ensure_ascii=False) + "]"


if __name__ == "__main__":
    print(prepare(sys.argv[1], Path(sys.argv[2]).resolve()))
