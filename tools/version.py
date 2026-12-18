#!/usr/bin/env python3
"""The suite has one version, and it stands in more than one file.

    python3 tools/version.py --check        # says the version; fails when the files differ
    python3 tools/version.py --set 0.4.0    # writes it to every one of them; `make version V=0.4.0`

A release is one package to whoever installs it, so the app, its command, the plan's programs and the
worker carry one number: the tag's. All eight places must be present in a release.
"""
import os
from pathlib import Path
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

PLIST = r"(<key>CFBundleShortVersionString</key>\s*<string>)([^<]*)(</string>)"

# (file, what it is, a pattern with three groups: before, the version, after)
PLACES = [
    ("packaging/Info.plist", "the Mac app", PLIST),
    ("tools/dojo-mcp.py", "the dojo command", r'(^VERSION = ")([^"]*)(")'),
    ("bocka/packaging/Info.plist", "the plan's Mac app", PLIST),
    ("bocka/Sources/BockaCore/Version.swift", "the plan's programs", r'(static let current = ")([^"]*)(")'),
    ("deshi/Cargo.toml", "the worker", r'(\[package\]\nname = "xyntetik-deshi"\nversion = ")([^"]*)(")'),
    ("deshi/Cargo.lock", "the worker's lock", r'(\[\[package\]\]\nname = "xyntetik-deshi"\nversion = ")([^"]*)(")'),
    ("dojo-runner/Cargo.toml", "the controller", r'(\[package\]\nname = "dojo-runner"\nversion = ")([^"]*)(")'),
    ("dojo-runner/Cargo.lock", "the controller's lock", r'(\[\[package\]\]\nname = "dojo-runner"\nversion = ")([^"]*)(")'),
]


def read(root=ROOT):
    """What each place says: a list of (file, what, version or None when the pattern is not found)."""
    found = []
    for path, what, pattern in PLACES:
        full = os.path.join(root, path)
        if not os.path.exists(full):
            found.append((path, what, None))
            continue
        match = re.search(pattern, Path(full).read_text(encoding="utf-8"), re.M)
        found.append((path, what, match.group(2) if match else None))
    return found


def check(root=ROOT, out=sys.stdout):
    found = read(root)
    versions = {version for _, _, version in found}
    if len(found) == 0:
        print("version: none of the files that carry the version is here", file=out)
        return 1
    if None in versions or len(versions) != 1:
        print("version: the files do not agree; `make version V=<version>` sets them all", file=out)
        for path, what, version in found:
            print("  %-40s %-20s %s" % (path, what, version if version is not None else "not found in the file"), file=out)
        return 1
    print("version: %s in %d files" % (versions.pop(), len(found)), file=out)
    return 0


def write(version, root=ROOT, out=sys.stdout):
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        print("version: %r is not of the form 1.2.3" % version, file=out)
        return 2
    if any(v is None for _, _, v in read(root)):
        return check(root, out)
    for path, what, pattern in PLACES:
        full = os.path.join(root, path)
        if not os.path.exists(full):
            continue
        text = Path(full).read_text(encoding="utf-8")
        changed, count = re.subn(pattern, lambda m: m.group(1) + version + m.group(3), text, count=1, flags=re.M)
        if count != 1:
            print("version: %s (%s) has no version where one is expected; nothing more was written" % (path, what), file=out)
            return 1
        if changed != text:
            with open(full, "w", encoding="utf-8") as f:
                f.write(changed)
    return check(root, out)


def main(arguments):
    if arguments == ["--check"]:
        return check()
    if len(arguments) == 2 and arguments[0] == "--set":
        return write(arguments[1])
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
