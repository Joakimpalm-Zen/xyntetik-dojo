"""Build and check Cargo notices against the actual checksum-locked archives."""
import hashlib
import io
import json
from pathlib import Path
import re
import subprocess
import tarfile

BASE = Path("packaging/notices")
REGISTRY = "registry+https://github.com/rust-lang/crates.io-index"
NOTICE = re.compile(r"(?:licen[cs]e|copying|unlicense|notices?|copyright|authors|patents)(?:[._-].*)?$", re.I)

# The published archive omits LICENSE. The exact upstream revision includes
# it. This exception is pinned to both the archive and the upstream text.
CLIPBOARD = "clipboard-win-5.5.0"
ARCHIVE = "9b76efc7832e7f5d7c01ab24ca5cd8041a47dd58e2f6054bfb53a815a2b4bf6f"
BOOST = "c9bff75738922193e67fa726fa225535870d2aa1059f91452c411736284ad566"

# A filename alone cannot establish that the selected grant is present.
# These are sanity checks. Review the diff on each new or changed pin.
MARKS = {
    "MIT": ("permission is hereby granted", "free of charge", "software is provided", "warranty"),
    "Apache-2.0": ("apache license version 2.0", "terms and conditions", "limitation of liability"),
    "ISC": ("permission to use, copy, modify", "purpose with or without fee", "warranties"),
    "MPL-2.0": ("mozilla public license version 2.0", "distribution of executable form", "exhibit b"),
    "BSL-1.0": ("boost software license - version 1.0", "permission is hereby granted", "warranty"),
    "Unicode-3.0": ("unicode license v3", "copyright and permission notice", "warranty"),
    "CDLA-Permissive-2.0": ("community data license agreement", "permissive - version 2.0"),
    "BSD-3-Clause": ("redistribution and use", "endorse", "warranties"),
}


def pins(lock):
    import tomllib
    for p in tomllib.loads(lock.read_text())["package"]:
        if "source" not in p:
            continue
        name, version = p["name"], p["version"]
        sha = p.get("checksum", "")
        if (p["source"] != REGISTRY or not re.fullmatch("[a-f0-9]{64}", sha)
                or not re.fullmatch("[a-zA-Z0-9_-]+", name)
                or not re.fullmatch("[a-zA-Z0-9.+-]+", version)):
            raise ValueError(f"{name} {version}: need a checksummed crates.io pin")
        yield name, version, f"{REGISTRY}/{name}@{version}#{sha}"


def select(policy, expression):
    # Only the forms actually reviewed. Require a decision for each exact
    # disjunction, including Cargo's historical slash spelling of OR.
    if not expression:
        raise ValueError("missing SPDX license")
    selected = []
    groups = expression.split(" AND ")
    for group in groups:
        grouped = group.startswith("(") and group.endswith(")")
        if grouped:
            group = group[1:-1]
        alternatives = group.replace("/", " OR ").split(" OR ")
        choice = group
        if len(alternatives) > 1:
            if len(groups) > 1 and not grouped:
                raise ValueError(f"unreviewed compound license choice: {expression}")
            decision = policy["decisions"].get(expression)
            choice = decision["choose"] if decision else policy["choices"].get(group)
            if choice not in alternatives:
                raise ValueError(f"unresolved license choice for {expression}")
        if choice not in policy["accepted"] or choice not in MARKS:
            raise ValueError(f"license not accepted: {choice}")
        selected.append(choice)
    return " AND ".join(dict.fromkeys(selected))


def check_texts(selected, files):
    folded = [" ".join(s.lower().split()) for s in files.values()]
    if not all(folded):
        raise ValueError("empty license or notice text")
    for grant in selected.split(" AND "):
        if not any(all(mark in text for mark in MARKS[grant]) for text in folded):
            raise ValueError(f"missing license text for {grant}")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def read_pin(cache, name, version, key, policy, base):
    folder = f"{name}-{version}"
    checksum = key.split("#")[-1]
    matches = list(cache.glob(f"*/{folder}.crate"))
    if not matches:
        raise ValueError("missing registry archive, run cargo fetch --locked")
    for path in matches:
        data = path.read_bytes()
        if digest(data) == checksum:
            break
    else:
        raise ValueError("registry archive checksum differs from Cargo.lock")
    import tomllib
    files = {}
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
        manifest = archive.extractfile(f"{folder}/Cargo.toml")
        pkg = tomllib.loads(manifest.read().decode())["package"]
        if (pkg["name"], pkg["version"]) != (name, version):
            raise ValueError("crate identity differs from Cargo.lock")
        expression = pkg.get("license")
        selected = select(policy, expression)
        for member in archive:
            path = Path(member.name)
            if member.isdir() or not NOTICE.fullmatch(path.name):
                continue
            if not member.isfile() or ".." in path.parts or path.parts[0] != folder:
                raise ValueError(f"unexpected notice path {path}")
            label = str(path.relative_to(folder))
            if label in files:
                raise ValueError(f"duplicate notice {label}")
            text = archive.extractfile(member).read().decode()
            files[label] = "\n".join(line.rstrip() for line in text.strip().splitlines()) + "\n"
    if folder == CLIPBOARD and checksum == ARCHIVE and expression == "BSL-1.0":
        data = (base / "cargo" / (BOOST + ".txt")).read_bytes()
        if digest(data) != BOOST:
            raise ValueError("upstream clipboard-win LICENSE checksum differs")
        files["LICENSE (upstream)"] = data.decode()
    check_texts(selected, files)
    entry = dict(license=expression, selected=selected, files={
        label: digest(text.encode()) for label, text in sorted(files.items())})
    return entry, files


TARGETS = ("x86_64-unknown-linux-gnu", "aarch64-unknown-linux-gnu", "aarch64-apple-darwin")


def tree(lock, target, edges):
    import tomllib
    if lock.name != "Cargo.lock":
        raise ValueError("use the Cargo.lock next to the program manifest")
    local, registry = set(), set()
    for package in tomllib.loads(lock.read_text())["package"]:
        names = registry if "source" in package else local
        names.add(f"{package['name']}@{package['version']}")
    if local & registry:
        raise ValueError("ambiguous local and registry package identity")
    output = subprocess.check_output([
        "cargo", "tree", "--manifest-path", "Cargo.toml", "--locked", "--offline",
        "--target", target, "-e", edges,
        "--prefix", "none", "--no-dedupe", "--format", "{p}", "--color", "never",
    ], cwd=lock.parent, text=True)
    names = set()
    for line in output.splitlines():
        # A local path or proc-macro annotation may precede the dedup marker.
        match = re.fullmatch(r"([\w-]+) v([\w.+-]+)(?: \(.*\))?", line.removesuffix(" (*)"))
        if not match:
            raise ValueError(f"{target}: unexpected cargo tree output")
        names.add("@".join(match.groups()))
    if not names.intersection(local):
        raise ValueError(f"{target}: cargo tree did not resolve a local program")
    return names - local


def resolve(lock, packages):
    linked, built = {}, set()
    known = {f"{name}@{version}" for name, version, _ in packages}
    for target in TARGETS:
        shipped = tree(lock, target, "normal,no-proc-macro")
        all_build = tree(lock, target, "normal,build")
        unknown = (shipped | all_build) - known
        if unknown:
            raise ValueError(f"{target}: unknown package(s) {sorted(unknown)}")
        if not shipped <= all_build:
            raise ValueError(f"{target}: inconsistent cargo tree results")
        linked[target] = sorted(shipped)
        built.update(all_build)
    for pin in sorted(known.difference(*linked.values())):
        reason = ("build only (including procedural macros)" if pin in built
                  else "outside release builds (other targets or tests)")
        print(f"Omitted {pin}: {reason}")
    return linked


def rust_library(lock):
    def rustc(*args):
        return subprocess.check_output(["rustc", *args], cwd=lock.parent, text=True).strip()

    version = rustc("--version").split()[1]
    path = Path(rustc("--print", "sysroot")) / "share/doc/rust/COPYRIGHT-library.html"
    text = path.read_text(encoding="utf-8")
    if "Copyright notices for The Rust Standard Library" not in text:
        raise ValueError("missing Rust standard library notice")
    return version, ("\n".join(line.rstrip() for line in text.strip().splitlines()) + "\n").encode()


def record_path(base, lock):
    # Swift packaging has neither Cargo nor a registry cache. Bind the
    # offline record to both inputs and re-resolve them in the Cargo job.
    manifest = lock.with_name("Cargo.toml")
    key = digest(manifest.read_bytes() + b"\0" + lock.read_bytes())
    return base / "cargo-targets" / (key + ".json")


def linked_pins(packages, targets):
    if set(targets) != set(TARGETS) or any(not isinstance(p, list) for p in targets.values()):
        raise ValueError("incomplete release target set")
    wanted = set().union(*targets.values())
    result = [p for p in packages if f"{p[0]}@{p[1]}" in wanted]
    if len(result) != len(wanted):
        raise ValueError("target set differs from Cargo.lock")
    return result


def sync(root, lock, cache, update):
    base = root / BASE
    policy = json.loads((base / "cargo-licenses.json").read_text())
    packages = sorted(pins(lock))
    targets = resolve(lock, packages)
    rust_version, library = rust_library(lock)
    record = record_path(base, lock)
    snapshot = dict(targets=targets, rust=rust_version, library=digest(library))
    entries = {}
    texts = {snapshot["library"]: library}
    for name, version, key in linked_pins(packages, targets):
        try:
            entry, files = read_pin(cache, name, version, key, policy, base)
        except (ValueError, KeyError, tarfile.TarError) as error:
            raise ValueError(f"{name} {version}: {error}") from error
        entries[key] = entry
        for label, text in files.items():
            texts[entry["files"][label]] = text.encode()
    catalog = base / "cargo.json"
    if update:
        (base / "cargo").mkdir(exist_ok=True)
        for sha, data in texts.items():
            (base / "cargo" / (sha + ".txt")).write_bytes(data)
        existing = json.loads(catalog.read_text()) if catalog.exists() else {}
        existing.update(entries)
        catalog.write_text(json.dumps(existing, indent=2, sort_keys=True) + "\n")
        record.parent.mkdir(exist_ok=True)
        record.write_text(json.dumps(snapshot, indent=2, sort_keys=True) + "\n")
    if not record.is_file() or json.loads(record.read_text()) != snapshot:
        raise ValueError("Cargo target sets or Rust standard library differ from the recorded inputs")
    actual = json.loads(catalog.read_text())
    if any(actual.get(key) != value for key, value in entries.items()):
        raise ValueError("Cargo catalog differs from the locked registry archives")
    for sha, data in texts.items():
        if (base / "cargo" / (sha + ".txt")).read_bytes() != data:
            raise ValueError(f"Cargo license text differs from registry: {sha}")


def reviewed(root, locks):
    base = root / BASE
    packages = set()
    libraries = set()
    for lock in locks:
        locked = sorted(pins(lock))
        record = record_path(base, lock)
        if not record.is_file():
            raise ValueError("missing Cargo target resolution, run --update-crates")
        snapshot = json.loads(record.read_text())
        packages.update(linked_pins(locked, snapshot["targets"]))
        libraries.add((snapshot["rust"], snapshot["library"]))
    for version, sha in sorted(libraries):
        label = f"Rust standard library {version}"
        if not re.fullmatch("[a-f0-9]{64}", sha):
            raise ValueError(f"{label}: invalid library digest")
        data = (base / "cargo" / (sha + ".txt")).read_bytes()
        if not data.strip() or digest(data) != sha:
            raise ValueError(f"{label}: wrong library notice digest")
        yield label, label, {"COPYRIGHT-library.html": data.decode()}
    catalog = base / "cargo.json"
    entries = json.loads(catalog.read_text()) if catalog.exists() else {}
    policy = json.loads((base / "cargo-licenses.json").read_text())
    for name, version, key in sorted(packages):
        if key not in entries:
            raise ValueError(f"no Cargo catalog entry for {name} {version}")
        entry = entries[key]
        selected = select(policy, entry["license"])
        if selected != entry["selected"]:
            raise ValueError(f"{name}: license selection changed")
        files = {}
        for label, sha in entry["files"].items():
            if not re.fullmatch("[a-f0-9]{64}", sha):
                raise ValueError(f"{name}: invalid license digest")
            text = (base / "cargo" / (sha + ".txt")).read_bytes()
            if digest(text) != sha:
                raise ValueError(f"{name}: wrong license text digest")
            files[label] = text.decode()
        check_texts(selected, files)
        header = f'{name} {version}  {key}  {entry["license"]}  selected {selected}'
        if "MPL-2.0" in selected:
            header += f"\nUnmodified source under MPL-2.0: https://crates.io/api/v1/crates/{name}/{version}/download"
        yield header, f"{name} {version}", files
