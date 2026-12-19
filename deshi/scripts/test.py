#!/usr/bin/env python3
"""Run the locked Rust suite with an empty home and reject undeclared writes."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile


def main():
    env = os.environ.copy()
    # Keep the caller's toolchain and dependency cache available to Cargo.
    env.setdefault("CARGO_HOME", str(Path.home() / ".cargo"))
    env.setdefault("RUSTUP_HOME", str(Path.home() / ".rustup"))
    for name in list(env):
        if name.startswith(("DOJO_", "DESHI_", "XDG_")):
            del env[name]
    # Apple's Python caches imported modules under HOME. Keep the empty-home check strict.
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    with tempfile.TemporaryDirectory(prefix="deshi-test-home-") as home:
        env["HOME"] = home
        result = subprocess.run(["cargo", "test", "--locked", *sys.argv[1:]], env=env)
        if any(Path(home).iterdir()):
            print("Tests wrote to HOME. Give persistent state a test-owned temporary directory.",
                  file=sys.stderr)
            return 1
        return result.returncode


if __name__ == "__main__":
    sys.exit(main())
