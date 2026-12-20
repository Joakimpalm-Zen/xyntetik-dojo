#!/usr/bin/env python3
"""Build the offline catalogue from Runner's published docs/model-tiers.json.

Pass that file as the sole argument. Only the text GGUFs selectable by the
controller are included. File names are checked again at the header probe.
"""
import json
from pathlib import Path
import re
import sys

MOE = {"afmoe", "deepseek2", "flint", "inkling2_loop", "lfm2moe", "mellum", "nemochonk",
       "nemotron_h_moe", "qwen35moe", "qwen3moe", "qwen4exp", "gpt-oss"}


def catalog(rows):
    # This reviewed entry predates its inclusion in Runner's published tiers.
    nemo = "NemoChonk-Nano-95B-A7B-Preview-Q8_0-MXFP4"
    key = f"Joakimpalm-Zen/{nemo}-GGUF:{nemo}"
    entries = {key: dict(spec=key, files=[nemo + ".gguf"], bytes=55111639040, architecture="nemochonk", sparse=True)}
    for row in rows:
        if row["tier"] not in ("tier1", "tier2") or "text" not in row.get("envelope", {}).get("features", []):
            continue
        files = row["files"]
        names = [f.get("path") or f["name"] for f in files]
        if not names or any(Path(name).parent != Path(names[0]).parent for name in names):
            continue
        if any(f["repo"] != files[0]["repo"] for f in files):
            continue  # Auxiliary files in other repositories are not a GGUF split.
        if not all(name.lower().endswith(".gguf") for name in names):
            continue
        stem = re.sub(r"-00001-of-[0-9]{5}$", "", Path(names[0]).stem)
        if len(files) > 1 and [Path(n).name for n in names] != [f"{stem}-{i:05}-of-{len(files):05}.gguf" for i in range(1, len(files) + 1)]:
            continue  # Incomplete splits cannot be checked or downloaded.
        spec = files[0]["repo"] + ":" + stem
        arch = row["architecture"]
        sparse = arch in MOE or (arch == "gemma4" and "26B-A4B" in row["model"])
        entries[spec] = dict(spec=spec, files=names, bytes=sum(f["bytes"] for f in files),
                             architecture=arch, sparse=sparse)
    return [entries[key] for key in sorted(entries)]


if __name__ == "__main__":
    models = catalog(json.loads(Path(sys.argv[1]).read_text())["rows"])
    destination = Path(__file__).resolve().parents[1] / "dojo-runner" / "models.json"
    destination.write_text("[\n" + ",\n".join("  " + json.dumps(m) for m in models) + "\n]\n")
