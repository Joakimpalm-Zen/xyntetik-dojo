"""Build and check Cargo notices against the actual checksum-locked archives."""
import hashlib
import io
import json
from pathlib import Path
import re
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
            choice = policy["choices"].get(group)
            if choice not in alternatives:
                raise ValueError(f"unresolved license choice for {expression}")
        if choice not in policy["accepted"] or choice not in MARKS:
            raise ValueError(f"license not accepted: {choice}")
        selected.append(choice)
    return " AND ".join(selected)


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


def sync(root, lock, cache, update):
    base = root / BASE
    policy = json.loads((base / "cargo-licenses.json").read_text())
    entries = {}
    texts = {}
    for name, version, key in sorted(pins(lock)):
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
        catalog.write_text(json.dumps(entries, indent=2, sort_keys=True) + "\n")
    if json.loads(catalog.read_text()) != entries:
        raise ValueError("Cargo catalog differs from the locked registry archives")
    for sha, data in texts.items():
        if (base / "cargo" / (sha + ".txt")).read_bytes() != data:
            raise ValueError(f"Cargo license text differs from registry: {sha}")


def reviewed(root, lock):
    base = root / BASE
    packages = sorted(pins(lock))
    catalog = base / "cargo.json"
    entries = json.loads(catalog.read_text()) if catalog.exists() else {}
    policy = json.loads((base / "cargo-licenses.json").read_text())
    for name, version, key in packages:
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
