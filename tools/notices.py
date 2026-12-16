"""Generate and verify the release notices offline, using reviewed upstream texts."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import cargo_notices

ROOT = Path(__file__).resolve().parents[1]
CATALOG = ROOT / "packaging/notices/catalog.json"
OUTPUT = ROOT / "THIRD-PARTY-NOTICES"
RUNTIME = "packaging/notices/swift-runtime.license"


def dependencies(root):
    for package in [root, root / "bocka"]:
        if package != root and not package.is_dir():
            continue
        pins = json.loads((package / "Package.resolved").read_text())["pins"]
        for pin in pins:
            state = pin["state"]
            yield (pin["identity"], state.get("version", ""), pin["location"] + "#" + state["revision"])


def normalized(path):
    return "\n".join(line.rstrip() for line in path.read_text().strip().splitlines())


def verify_checkout(folder, key, files, root):
    revision = subprocess.check_output(["git", "-C", folder, "rev-parse", "HEAD"], text=True).strip()
    if revision != key.rsplit("#", 1)[1]:
        raise ValueError(f"{folder.name} does not match Package.resolved")
    for path in folder.iterdir():
        if path.name.upper().split(".")[0] in ("LICENSE", "LICENCE", "NOTICE", "COPYING") and path.is_file():
            if path.name not in files or normalized(path) != normalized(root / files[path.name]):
                raise ValueError(f"unmatched upstream text in {path}")
    if any(not (folder / name).is_file() for name in files):
        raise ValueError(f"missing upstream text in {folder}")


def program_locks(root):
    # Each shipped Rust program has a top-level component directory.
    return sorted(set(root.glob("*/Cargo.lock")) |
                  {p.with_name("Cargo.lock") for p in root.glob("*/Cargo.toml")})


def render(root=ROOT, checkouts=None):
    catalog = json.loads(CATALOG.read_text())
    headers = ["Xyntetik Dojo third-party notices", "Generated from the dependency locks by tools/notices.py.",
               "Includes all locked dependencies, even those used only by some builds."]
    texts = {}

    def add(source, label):
        text = (root / source).read_text().strip()
        if not text:
            raise ValueError(f"empty notice for {label}")
        texts.setdefault(text, []).append(label)

    for name, version, key in sorted(set(dependencies(root))):
        files = catalog.get(key, {})
        if not any(k.upper().startswith(("LICENSE", "LICENCE", "COPYING")) for k in files):
            raise ValueError(f"no reviewed license for {name} {version} ({key})")
        if checkouts is not None and key.startswith("https://"):
            folder = next((p for p in checkouts.iterdir() if p.name.lower() == name), None)
            if not folder:
                raise ValueError(f"no checkout for {name}")
            verify_checkout(folder, key, files, root)
        label = f"{name} {version}".strip()
        headers.append(f"{label}  {key}")
        for filename, source in files.items():
            add(source, f"{label}  {filename}")
        if name == "swift-crypto":
            add("LICENSE", "BoringSSL libcrypto bundled with Swift Crypto (The BoringSSL Authors)")
    locks = program_locks(root)
    if locks:
        headers[2] = "Includes locked Swift dependencies and Rust dependencies linked on any release target."
        for header, label, files in cargo_notices.reviewed(root, locks):
            headers.append(header)
            for filename, text in files.items():
                texts.setdefault(text.strip(), []).append(f"{label}  {filename}")
    add(RUNTIME, "Swift runtime (static Linux builds)")
    blocks = ["\n".join(headers)]
    for text, labels in texts.items():
        blocks.append("\n".join(labels) + "\n" + "=" * 64 + "\n" + text)
    return ("\n\n".join(blocks) + "\n").encode()


def matches(copyright_file, notices):
    return bool(notices.strip()) and copyright_file.endswith(notices)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--write", action="store_true")
    mode.add_argument("--deb", type=Path)
    mode.add_argument("--update-crates", action="store_true", help="generate Cargo catalog and texts for review")
    mode.add_argument("--check-crates", action="store_true", help="compare with cargo fetch --locked archives")
    parser.add_argument("--cargo-lock", type=Path, action="append", help="limit registry checks to these locks")
    parser.add_argument("--checkouts", type=Path)
    args = parser.parse_args()
    if args.update_crates or args.check_crates:
        home = Path(os.environ.get("CARGO_HOME", Path.home() / ".cargo"))
        locks = args.cargo_lock or program_locks(ROOT)
        if not locks:
            raise ValueError("no Cargo program found")
        for lock in locks:
            cargo_notices.sync(ROOT, lock, home / "registry/cache", args.update_crates)
        print("Cargo catalog matches the registry archives")
        if args.update_crates:
            return
    expected = render(checkouts=args.checkouts)
    if args.write:
        OUTPUT.write_bytes(expected)
    if OUTPUT.read_bytes() != expected:
        raise ValueError("THIRD-PARTY-NOTICES is stale. Review the locks and run python3 tools/notices.py --write")
    if args.deb:
        with tempfile.TemporaryDirectory() as directory:
            subprocess.run(["dpkg-deb", "-x", args.deb, directory], check=True)
            actual = Path(directory, "usr/share/doc/xyntetik-dojo/copyright").read_bytes()
            if not matches(actual, expected):
                raise ValueError("incomplete third-party notices in the Debian package")
    print("Third-party notices verified")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"notices: {error}")
