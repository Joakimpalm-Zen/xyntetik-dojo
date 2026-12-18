"""Run Swift tests in their own temporary directory and catch files left behind."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile


def toolchain_file(path):
    # SwiftPM keeps empty cache locks and empty directory markers between runs.
    if path.is_symlink():
        return False
    # Apple Swift writes macro expansions here on a fresh build.
    if path.name == "swift-generated-sources" and path.is_dir():
        return all(not p.is_symlink() and p.is_file() and p.suffix == ".swift" for p in path.iterdir())
    if path.name.startswith("_") and path.suffix == ".lock" and path.is_file():
        return path.stat().st_size == 0
    if path.name.startswith("TemporaryDirectory.") and path.is_dir():
        marker = path / ".keep-directory"
        return (list(path.iterdir()) == [marker] and not marker.is_symlink()
                and marker.is_file() and marker.stat().st_size == 0)
    return False


def main():
    with tempfile.TemporaryDirectory(prefix="dojo-") as root:
        result = subprocess.run(["swift", "test", *sys.argv[1:]], env=dict(os.environ, TMPDIR=root, DOJO_TEST_TEMP=root))
        left = sorted(p.name for p in Path(root).iterdir() if not toolchain_file(p))
        if left:
            print(f"Swift tests left {len(left)} temporary entries behind:", file=sys.stderr)
            for name in left[:12]:
                print(f"  {name!r}", file=sys.stderr)
        return result.returncode or int(bool(left))


if __name__ == "__main__":
    sys.exit(main())
