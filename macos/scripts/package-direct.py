#!/usr/bin/env python3
"""Stage a bundled Cascade app for local review or signed direct distribution.

Requires a completed Xcode build followed by bundle-backend.sh. Never changes the
input app, installs it, publishes a feed, or accesses application data.
"""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile


def run(*args):
    subprocess.run([str(arg) for arg in args], check=True)


def mach_o(path):
    if not path.is_file() or path.is_symlink():
        return False
    with path.open("rb") as file:
        return file.read(4) in {
            b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe",
            b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
            b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
            b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
        }


CONFIG = Path(__file__).resolve().parents[1] / "Resources" / "Configs"


def cloud_entitlements(profile, target):
    """The entitlements of a build that uses iCloud, as `profile` grants them; written to `target`.

    macOS will not launch an app whose restricted entitlements its embedded profile does not grant,
    so a profile that lacks one is refused here, before anything is signed."""
    decoded = subprocess.check_output(["security", "cms", "-D", "-i", str(profile)])
    granted = plistlib.loads(decoded)["Entitlements"]
    wanted = plistlib.loads((CONFIG / "CascadeCloud.entitlements").read_bytes())
    # Settings → Remote's invitation links. A profile without it still makes a build, which offers none.
    links = "com.apple.developer.icloud-extended-share-access"
    grant = granted.get(links)
    if grant == "*" or "InProcessOneTimeLinks" in (grant or []):
        wanted[links] = ["InProcessOneTimeLinks"]
    else:
        print("warning: the provisioning profile does not grant one-time iCloud links; this build cannot invite people")
    wanted["com.apple.developer.aps-environment"] = "production"
    wanted["com.apple.developer.icloud-container-environment"] = "Production"
    for key in ["com.apple.application-identifier", "com.apple.developer.team-identifier"]:
        if key not in granted:
            raise RuntimeError(f"The provisioning profile has no {key}")
        wanted[key] = granted[key]
    if not granted["com.apple.application-identifier"].endswith(".com.alexcding.cascade"):
        raise RuntimeError("The provisioning profile is for another app")
    for key, value in wanted.items():
        if not key.startswith("com.apple.developer."):
            continue
        grant = granted.get(key)
        grants = grant if isinstance(grant, list) else [grant]
        if grant != "*" and any(item not in grants for item in (value if isinstance(value, list) else [value])):
            raise RuntimeError(f"The provisioning profile does not grant {key} {value}")
    target.write_bytes(plistlib.dumps(wanted))
    return target


def sign_app(app, identity, local, app_entitlements=CONFIG / "Cascade.entitlements"):
    common = ["codesign", "--force", "--sign", identity]
    if not local:
        common += ["--options", "runtime", "--timestamp"]
    # Sign leaf binaries before their containing bundles. Preserve Sparkle's
    # declared entitlements while giving all embedded code the same signing team.
    binaries = [path for path in app.rglob("*") if mach_o(path)]
    for binary in sorted(binaries, key=lambda p: (-len(p.parts), str(p))):
        entitlements = []
        if binary == app / "Contents/MacOS/Cascade":
            entitlements = ["--entitlements", app_entitlements]
        elif binary == app / "Contents/Helpers/codex-acp":
            entitlements = ["--entitlements", CONFIG / "CodexACP.entitlements"]
        elif "Frameworks" in binary.parts:
            entitlements = ["--preserve-metadata=entitlements"]
        run(*common, *entitlements, binary)
    bundles = [p for p in app.rglob("*") if p.is_dir() and not p.is_symlink()
               and p.suffix in {".framework", ".xpc", ".app", ".bundle"}]
    for bundle in sorted(bundles, key=lambda p: (-len(p.parts), str(p))):
        # Resource-only bundles have no executable and need no code signature.
        info_paths = [bundle / "Contents/Info.plist", bundle / "Resources/Info.plist", bundle / "Info.plist"]
        infos = [p for p in info_paths if p.is_file()]
        if not infos or not plistlib.loads(infos[0].read_bytes()).get("CFBundleExecutable"):
            continue
        run(*common, "--preserve-metadata=entitlements", bundle)
    run(*common, "--entitlements", app_entitlements, app)
    run("codesign", "--verify", "--deep", "--strict", app)


def slim(app, symbols):
    """Take out what no one who runs the app needs: Intel copies, since the app is for Apple silicon alone, and the names of
    private functions. The binaries as they were go to `symbols`, to read a crash report with."""
    for binary in [path for path in app.rglob("*") if mach_o(path)]:
        if len(subprocess.check_output(["lipo", "-archs", str(binary)], text=True).split()) > 1:
            run("lipo", binary, "-thin", "arm64", "-output", binary)
    symbols.mkdir()
    for relative in ["Contents/MacOS/Cascade", "Contents/Frameworks/libcascade_terminal.dylib"]:
        binary = app / relative
        shutil.copy2(binary, symbols / binary.name)
        run("strip", "-S", "-x", binary)


def archive(app, target):
    run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, target)


def notarize(artifact, credentials):
    response = subprocess.check_output(["xcrun", "notarytool", "submit", str(artifact), *credentials,
                                        "--wait", "--output-format", "json"], text=True)
    result = json.loads(response)
    if result.get("status") != "Accepted":
        raise RuntimeError(f"Notarization {result.get('id', '')}: {result.get('status', 'unknown')}")


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True, help="New directory; existing output is never replaced")
    signing = parser.add_mutually_exclusive_group(required=True)
    signing.add_argument("--local", action="store_true", help="Ad-hoc app for local review; no Apple submission")
    signing.add_argument("--identity", help="Developer ID Application signing identity")
    parser.add_argument("--provisioning-profile", type=Path,
                        help="Developer ID profile granting iCloud and pushes, for Connect from anywhere; without it the app is built without")
    parser.add_argument("--notary-profile", help="Existing notarytool Keychain profile")
    # An App Store Connect API key, used as is: nothing is read from or written to the Keychain,
    # so a noninteractive session cannot be refused.
    parser.add_argument("--notary-key", type=Path, help="App Store Connect API key (.p8); instead of a profile")
    parser.add_argument("--notary-key-id", help="The API key's ID")
    parser.add_argument("--notary-issuer", help="The API key's issuer ID")
    args = parser.parse_args()
    app = args.app.resolve()
    destination = args.output.resolve()
    key = (args.notary_key, args.notary_key_id, args.notary_issuer)
    if any(key) and not all(key):
        parser.error("--notary-key, --notary-key-id and --notary-issuer go together")
    if all(key) and args.notary_profile:
        parser.error("Choose a notary Keychain profile or an API key, not both")
    if all(key) and not args.notary_key.is_file():
        parser.error(f"No API key at {args.notary_key}")
    credentials = (["--key", str(args.notary_key), "--key-id", args.notary_key_id, "--issuer", args.notary_issuer]
                   if all(key) else ["--keychain-profile", args.notary_profile] if args.notary_profile else None)
    if args.provisioning_profile and args.local:
        parser.error("An ad-hoc app cannot use a provisioning profile")
    if args.provisioning_profile and not args.provisioning_profile.is_file():
        parser.error(f"No provisioning profile at {args.provisioning_profile}")
    if args.local and credentials:
        parser.error("Local packaging does not submit to Apple")
    if not args.local and (not args.identity.startswith("Developer ID Application:") or not credentials):
        parser.error("Distribution needs a Developer ID Application identity and a notary Keychain profile or API key")
    if destination == app or app in destination.parents:
        parser.error("Output must be outside the input app")
    if destination.exists():
        parser.error("Choose a new output directory; existing artifacts are preserved")
    if not app.is_dir() or app.suffix != ".app":
        parser.error("--app must be a completed Cascade.app bundle")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != "com.alexcding.cascade":
        parser.error("Unexpected application bundle identity")
    if not args.local and info.get("CascadeBuildConfiguration") != "Release":
        parser.error("Build the Release configuration before preparing a distribution")
    # The backend is linked into the app binary (crates/cascade-backend/src/ffi.rs);
    # only the PTY helper and the program Codex's chats go through ship as separate executables.
    for relative in ["Contents/Helpers/cascade-ptyd", "Contents/Helpers/codex-acp"]:
        if not (app / relative).is_file():
            parser.error("Run bundle-backend.sh before packaging: missing " + relative)
    # Loaded when a chat is first shown, so nothing else would miss it: every chat would be blank.
    if not (app / "Contents/Frameworks/libCascadeChatView.dylib").is_file():
        parser.error("The shared chat view was not built (build-chat-view.sh): missing Contents/Frameworks/libCascadeChatView.dylib")
    # The library is one kept from an earlier build when its source is the same; say so again before it is given to anyone.
    stamp = app / "Contents/Resources/ChatView.fingerprint"
    profile = "ship" if info.get("CascadeBuildConfiguration") == "Release" else "release"
    script = Path(__file__).resolve().parents[2] / "crates/cascade-chat-view/library.sh"
    source = subprocess.run([str(script), "mac", profile, "--fingerprint"], check=True, capture_output=True, text=True).stdout
    # The part before the dash is the source; the rest is the Xcode, and the one chosen here may not be the one that built it.
    if not stamp.is_file() or stamp.read_text().strip().split("-")[0] != source.strip().split("-")[0]:
        parser.error("The chat view in the app was not built from this source; build the app again")
    if (app / "Contents/Helpers/cascade-backend").exists():
        parser.error("Stale helper remains; rerun bundle-backend.sh: Contents/Helpers/cascade-backend")
    for relative in ["Contents/Helpers/cascade-node", "Contents/Resources/backend"]:
        if (app / relative).exists():
            parser.error("Legacy Node bundle remains; rerun bundle-backend.sh: " + relative)
    destination.parent.mkdir(parents=True, exist_ok=True)
    # Publish the directory only after every packaging/signing operation succeeds.
    with tempfile.TemporaryDirectory(prefix=".cascade-package-", dir=destination.parent) as temporary:
        stage = Path(temporary)
        result = stage / "result"
        result.mkdir()
        staged_app = result / "Cascade.app"
        run("ditto", app, staged_app)
        slim(staged_app, result / "symbols")
        entitlements = {}
        if args.provisioning_profile:
            entitlements = {"app_entitlements": cloud_entitlements(args.provisioning_profile, stage / "app.entitlements")}
            shutil.copyfile(args.provisioning_profile, staged_app / "Contents/embedded.provisionprofile")
        sign_app(staged_app, args.identity or "-", args.local, **entitlements)
        zip_path = result / "Cascade.zip"
        archive(staged_app, zip_path)
        if not args.local:
            notarize(zip_path, credentials)
            run("xcrun", "stapler", "staple", staged_app)
            run("xcrun", "stapler", "validate", staged_app)
            zip_path.unlink()
            archive(staged_app, zip_path)
        disk = stage / "disk"
        disk.mkdir()
        run("ditto", staged_app, disk / "Cascade.app")
        (disk / "Applications").symlink_to("/Applications", target_is_directory=True)
        dmg = result / "Cascade.dmg"
        run("hdiutil", "create", "-volname", "Cascade", "-srcfolder", disk,
            "-format", "ULMO", "-ov", dmg)
        if not args.local:
            run("codesign", "--sign", args.identity, "--timestamp", dmg)
            notarize(dmg, credentials)
            run("xcrun", "stapler", "staple", dmg)
            run("xcrun", "stapler", "validate", dmg)
        manifest = {"bundleID": info["CFBundleIdentifier"],
                    "backendRuntime": "rust-embedded",
                    "backendSHA256": digest(staged_app / "Contents/MacOS/Cascade"),
                    "version": info["CFBundleShortVersionString"], "build": info["CFBundleVersion"],
                    "distribution": "local-ad-hoc" if args.local else "developer-id-notarized",
                    "artifacts": {p.name: {"bytes": p.stat().st_size,
                                           "sha256": digest(p)}
                                  for p in [zip_path, dmg]}}
        (result / "release.json").write_text(json.dumps(manifest, indent=2) + "\n")
        shutil.move(result, destination)
    print(f"Prepared {destination / 'Cascade.app'}")
    print("No update feed was published. Sparkle archives still require your Ed25519 signature before publication.")


if __name__ == "__main__":
    main()
