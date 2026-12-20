"""Select CI jobs, then check their actual results against that selection."""
import json
import os
from pathlib import Path
import subprocess
import sys

PUBLIC = "Joakimpalm-Zen/xyntetik-dojo"
JOBS = {"ci", "linux", "bocka-linux", "deshi-linux", "runner-linux", "deb", "contracts"}


def select(paths, present, public, full):
    components = set()
    package = False
    for path in paths:
        root, _, rest = path.partition("/")
        name = path.split("/")[-1]
        if root in present:
            components.add(root)
            if (path in {"bocka/Package.swift", "bocka/Package.resolved"} or
                    path.startswith(("bocka/Sources/", "dojo-runner/tests/contract/"))):
                components.add("dojo")
        elif root in {".github", "bocka", "deshi", "dojo-runner"} or root == "Makefile":
            full = True
        elif root in {"Sources", "Tests", "tools", "packaging", "THIRD-PARTY-NOTICES"} or root.startswith("Package."):
            components.add("dojo")
        elif root == "docs" or path.endswith(".md"):
            continue
        else:
            full = True
        if "deshi" in present and path.startswith(("Tests/contract/deshi-hooks/", "Tests/contract/deshi-decide/")):
            components.add("deshi")
        if "dojo-runner" in present and path.startswith("Tests/contract/deshi-hooks/") and name.startswith("runner-turn-"):
            components.add("dojo-runner")
        if path in {"tools/notices.py", "tools/cargo_notices.py"} or path.startswith("packaging/notices/cargo"):
            package = True
            # Each Rust program compares its own part of the catalogue with the registry.
            components.update(present & {"deshi", "dojo-runner"})
        if (root == "packaging" or rest.startswith("packaging/") or
                name.endswith((".lock", ".resolved", ".plist", "-lock.json", "-version")) or
                name in {"VERSION", "Cargo.toml", "Package.swift", "THIRD-PARTY-NOTICES", "dojo-mcp.py", "notices.py"}):
            package = True
    if full:
        components = {"dojo"} | present
        package = True
    # The contracts exercise Bocka and Deshi. The controller has its own lifecycle tests.
    wanted = {"linux": "dojo" in components, "bocka-linux": "bocka" in components,
              "deshi-linux": "deshi" in components, "runner-linux": "dojo-runner" in components, "deb": package,
              "contracts": bool(components - {"dojo-runner"}) and {"bocka", "deshi"} <= present,
              "ci": public and bool(components & {"dojo", "bocka", "dojo-runner"})}
    return {name: str(flag).lower() for name, flag in wanted.items()}


def gate(needs):
    flags = needs.get("changes", {}).get("outputs", {})
    if set(flags) != JOBS or not all(v in ("true", "false") for v in flags.values()):
        return ["Missing or invalid job selection"]
    expected = {"changes": "success", "hygiene": "success"}
    # The hosted Mac reports separately. Its selection still has to be valid.
    expected.update({key: "success" if value == "true" else "skipped"
                     for key, value in flags.items() if key != "ci"})
    if set(needs) != set(expected):
        return ["Gate dependencies do not match the job list"]
    return [f"{job} expected {result}, got {needs[job].get('result')}"
            for job, result in expected.items() if needs[job].get("result") != result]


def changes():
    full = os.environ["GITHUB_EVENT_NAME"] != "pull_request"
    paths = []
    if not full:
        base, head = os.environ["BASE"], os.environ["HEAD"]
        if not base or not head:
            raise ValueError("Missing pull request revision")
        # A move out of a component must still test the old side of the move.
        diff = subprocess.check_output(["git", "diff", "--name-only", "--no-renames", "-z",
                                        f"{base}...{head}", "--"])
        paths = [os.fsdecode(p) for p in diff.split(b"\0") if p]
    present = {name for name in ("bocka", "deshi", "dojo-runner") if Path(name).is_dir()}
    flags = select(paths, present, os.environ["GITHUB_REPOSITORY"] == PUBLIC, full)
    for name, value in flags.items():
        print(f"{name}={value}")


if __name__ == "__main__":
    if sys.argv[1:] == ["changes"]:
        changes()
    elif sys.argv[1:] == ["gate"]:
        errors = gate(json.loads(os.environ["NEEDS"]))
        for error in errors:
            print(error)
        sys.exit(bool(errors))
    else:
        sys.exit("usage: ci.py changes | gate")
