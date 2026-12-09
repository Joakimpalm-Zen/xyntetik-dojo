#!/bin/sh
# Starts Xyntetik Runner for the pi panes. Nothing about Runner versions or models is written here:
#  - the binary is `runner` on PATH (yours), else ~/.dojo/runner/runner, downloaded from the latest release
#    and replaced when a newer release exists (checked against SHA256SUMS);
#  - the models are Runner's own roster, docs/model-tiers.json in its repository (Tier 1 and Tier 2 text
#    models), fetched on every start and kept as a copy for when the network is away.
# Every roster file no larger than this machine's RAM is asked about with `runner --info fit` on its first
# 16 MiB. A model fits when the weights that stay resident (the hot set for a Gemma E-series model, whose
# row-gathered token table is never resident; the whole file otherwise) are within a share of the memory
# the model runs in. That is the RAM: half, or DOJO_RUNNER_RAM_SHARE (0.75 for a machine that runs nothing
# else). On a machine whose graphics card has memory of its own (an NVIDIA card; not a Mac, whose GPU
# shares the RAM) it is the card's memory instead: three quarters, or DOJO_RUNNER_RAM_SHARE, so that the
# model, its cache and the desktop are all on the card. A model over that runs split between the card and
# the CPU, at the CPU's speed (owner, 2026-11-28: a 29 GiB model on a 16 GiB card). All that fit are written to
# ~/.dojo/runner/fits, largest resident weights first; the one named in ~/.dojo/runner/model (the picker
# writes it) or else the first is served, wired into RAM (--mlock): at the largest context of
# DOJO_RUNNER_CONTEXTS (262144 down to 16384) that the model was trained for and Runner's free-RAM verdict
# says FITS, with the cache that verdict names; when every context pages, at 16384 with a q8 cache. On a
# machine with such a card a context counts only when that verdict has every layer on the GPU. No
# context below 16384 is served, and a model trained for less is skipped: pi keeps 4096 tokens of the
# context for itself and its prompt takes about 2000, so a smaller context leaves a pi pane no room to
# answer (at 4096 every request asks for one token). `--pick` prints the choice and stops.
# A local override: ~/.dojo/runner/local, written by hand on this machine and kept in no repository, names one GGUF
# file to serve instead of the roster (file=, args= and env= lines; see serve_local below). With it the roster is not
# read; when it names a file that is not there, nothing is served (exit 6), never another model in its place.
# A Runner pane on another host (D12) sets three more: DOJO_RUNNER_PORT, the port to serve on (8080 when
# unset; a host's own 8080 may be someone else's); DOJO_RUNNER_MODEL, one roster id to serve instead of the
# largest that fits; and DOJO_RUNNER_TRAY=off. A Runner started over ssh never raises a tray: the pane owns
# the server, and closing it must leave nothing behind. A Runner without a tray (its help has no --tray) is
# started without the flag.
set -eu
# Numbers are compared and sorted as numbers whatever the owner's locale writes decimals with.
export LC_ALL=C
mode=${1:-serve}
home="${DOJO_RUNNER_HOME:-$HOME/.dojo/runner}"
release="https://github.com/Joakimpalm-Zen/xyntetik-runner/releases/latest"
roster_url="https://raw.githubusercontent.com/Joakimpalm-Zen/xyntetik-runner/main/docs/model-tiers.json"
contexts="${DOJO_RUNNER_CONTEXTS:-262144 131072 65536 32768 16384}"
# The smallest context a pi pane can work in (D22): pi's own reserve of 4096 plus its prompt plus room
# for an answer.
floor=16384
share="${DOJO_RUNNER_RAM_SHARE:-}"
port="${DOJO_RUNNER_PORT:-8080}"
pin="${DOJO_RUNNER_MODEL:-}"
case $port in
    ''|*[!0-9]*) echo "DOJO_RUNNER_PORT is '$port'; it must be a port number." >&2; exit 2 ;;
esac
if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then echo "DOJO_RUNNER_PORT is '$port'; it must be a port number." >&2; exit 2; fi
tray=""
if [ "${DOJO_RUNNER_TRAY:-}" = off ] || [ -n "${SSH_CONNECTION:-}" ]; then tray="--tray off"; fi
# The context served when Runner's verdict says every context pages right now.
fallback_ctx=16384
mkdir -p "$home/heads"
# The binary's name here: a Windows host (MSYS2 bash, as Dojo runs a pane there) keeps the release's .exe.
case "$(uname -s)" in
    MSYS*|MINGW*|CYGWIN*) exe=runner.exe ;;
    *) exe=runner ;;
esac

say() { printf '%s\n' "$*"; }
note() { printf '%s\n' "$*" >&2; }
kept=""
for ctx in $contexts; do
    case $ctx in ''|*[!0-9]*) continue ;; esac
    if [ "$ctx" -ge "$floor" ]; then kept="$kept $ctx"; else note "DOJO_RUNNER_CONTEXTS: $ctx is below the $floor a pi pane needs; left out."; fi
done
contexts=${kept# }
[ -n "$contexts" ] || contexts=$floor

checksum() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum -c -; else shasum -a 256 -c -; fi
}

# The tag of the latest release, from where GitHub's "latest" link points; empty when offline.
latest_tag() {
    curl -sI "$release" 2>/dev/null | awk 'tolower($1) == "location:" { print $2 }' | sed 's|.*/tag/||; s/[[:space:]]*$//'
}

download_runner() {
    case "$(uname -s)-$(uname -m)" in
        Darwin-arm64) asset="runner-macos-arm64" ;;
        Linux-x86_64) asset="runner-linux-x86_64" ;;
        MSYS*-x86_64|MINGW*-x86_64|CYGWIN*-x86_64) asset="runner-windows-x86_64.exe" ;;
        *) note "No Runner release for $(uname -s) $(uname -m): build it from source and put runner on PATH."; exit 2 ;;
    esac
    note "Downloading Runner $1 ($asset) to $home ..."
    # Into a part file, and into place only once the checksum line was found and matched.
    curl -fL -o "$home/$asset.part" "$release/download/$asset" &&
        curl -fsL -o "$home/SHA256SUMS" "$release/download/SHA256SUMS" &&
        # the line names the asset, after a "*" where the file is listed as binary (the Windows .exe is)
        line=$(tr -d '\r' < "$home/SHA256SUMS" | awk -v a="$asset" '{ n = $2; sub(/^\*/, "", n); if (n == a) { print; exit } }') &&
        [ -n "$line" ] &&
        (cd "$home" && printf '%s  %s\n' "$(printf '%s' "$line" | awk '{ print $1 }')" "$asset.part" | checksum >&2) &&
        mv "$home/$asset.part" "$home/$exe" && chmod +x "$home/$exe" && return 0
    rm -f "$home/$asset.part"
    note "Runner $1 could not be downloaded and verified."
    return 1
}

find_runner() {
    latest=$(latest_tag || true)
    # A runner of yours on PATH is used as it is. One inside ~/.dojo/bin is not yours: it is a stop-gap
    # copy and would shadow every release, so it is removed and the release is used.
    if [ "$home" = "$HOME/.dojo/runner" ] && [ -x "$HOME/.dojo/bin/runner" ]; then   # not from a staging copy (D40)
        note "Removing the stop-gap runner in ~/.dojo/bin; releases are followed from here on."
        rm -f "$HOME/.dojo/bin/runner"
    fi
    if command -v runner >/dev/null 2>&1; then
        bin=$(command -v runner)
        note "Runner $("$bin" --version 2>/dev/null | head -1 || true) at $bin (yours; the latest release is ${latest:-unknown})"
        say "$bin"
        return
    fi
    if [ -x "$home/$exe" ]; then
        have=$("$home/$exe" --version 2>/dev/null | awk '{ print $2 }' || true)
        if [ -n "$latest" ] && [ "v$have" != "$latest" ] && [ "$have" != "$latest" ]; then
            note "Runner $have is here; $latest is the latest release."
            download_runner "$latest" || note "Keeping Runner $have."
        fi
    else
        download_runner "${latest:-latest}"
    fi
    note "Runner $("$home/$exe" --version 2>/dev/null | head -1 || true) at $home/$exe"
    say "$home/$exe"
}

# This machine's RAM in bytes: sysctl's on a Mac, /proc/meminfo's where sysctl has no such name.
total_ram_bytes() {
    bytes=$(sysctl -n hw.memsize 2>/dev/null || true)
    case $bytes in
        ''|*[!0-9]*) awk '/^MemTotal:/ { printf "%.0f", $2 * 1024 }' /proc/meminfo ;;
        *) say "$bytes" ;;
    esac
}

# The memory of this machine's graphics card in bytes, when it has one with memory of its own, as Runner
# reports the machine (--info caps): a GPU whose memory is not the RAM. Nothing for a Mac, whose GPU shares
# the RAM, for a machine with no GPU Runner can use, and for a Runner too old to say.
card_bytes() {
    "$1" --info caps 2>/dev/null | python3 -c '
import json, sys
try:
    gpu = json.load(sys.stdin).get("gpu") or {}
    if gpu.get("unified_memory") is False and int(gpu.get("vram_bytes") or 0) > 0:
        print(int(gpu["vram_bytes"]))
except Exception:
    pass
' 2>/dev/null || true
}

# Runner's roster, fetched fresh when the network allows and it parses, else the kept copy.
roster_file() {
    if curl -fsL -o "$home/model-tiers.json.new" "$roster_url" 2>/dev/null \
        && python3 -I -c 'import json, sys; json.load(open(sys.argv[1]))["rows"]' "$home/model-tiers.json.new" 2>/dev/null; then
        mv "$home/model-tiers.json.new" "$home/model-tiers.json"
    else
        rm -f "$home/model-tiers.json.new"
        [ -s "$home/model-tiers.json" ] || { note "Runner's model roster could not be fetched and no copy is kept."; exit 4; }
        note "Using the kept copy of Runner's model roster; the network did not answer."
    fi
    say "$home/model-tiers.json"
}

# One line per candidate: id, repo, first file, its path in the repository, total bytes, number of files.
# Tier 1 and 2 text models, each no larger than this machine's RAM, largest first. A row missing a field is
# skipped. The path is the roster's `path` when the file sits in a folder of its repository, else its name:
# the Hub serves such a file only by its path (R10.28).
candidates() {
    python3 -I - "$1" "$2" <<'PY'
import json, sys
rows = json.load(open(sys.argv[1])).get("rows") or []
ram = int(sys.argv[2])
out = []
for r in rows:
    files = r.get("files") or []
    if r.get("tier") not in ("tier1", "tier2") or not files or not r.get("id"):
        continue
    if "text" not in ((r.get("envelope") or {}).get("features") or []):
        continue
    try:
        total = sum(int(f["bytes"]) for f in files)
        repo, name = files[0]["repo"], files[0]["name"]
        path = files[0].get("path") or name
    except (KeyError, TypeError, ValueError):
        continue
    if total > ram or "/" in name or not name.endswith(".gguf") or not path.endswith("/" + name) and path != name:
        continue
    out.append((total, r["id"], repo, name, path, len(files)))
for total, rid, repo, name, path, parts in sorted(out, reverse=True):
    print(rid, repo, name, path, total, parts)
PY
}

# The context a GGUF head says its model was trained for ({arch}.context_length), or nothing when the
# head does not carry it (a stub, a head cut before the key). The metadata is read key by key up to the
# tensor list; a head that ends inside it gives nothing.
trained_context() {
    python3 -I - "$1" <<'PYGGUF' 2>/dev/null
import struct, sys
f = open(sys.argv[1], "rb")
def take(n):
    b = f.read(n)
    if len(b) < n: raise EOFError
    return b
def u32(): return struct.unpack("<I", take(4))[0]
def u64(): return struct.unpack("<Q", take(8))[0]
def string(): return take(u64()).decode("utf-8", "replace")
sizes = {0: 1, 1: 1, 2: 2, 3: 2, 4: 4, 5: 4, 6: 4, 7: 1, 10: 8, 11: 8, 12: 8}
ints = {4: "<I", 5: "<i", 10: "<Q", 11: "<q"}
def value(t):
    if t == 8: return string()
    if t == 9:
        et, n = u32(), u64()
        return [value(et) for _ in range(n)]
    raw = take(sizes[t])
    return struct.unpack(ints[t], raw)[0] if t in ints else None
try:
    if take(4) != b"GGUF": sys.exit(1)
    if u32() < 2: sys.exit(1)
    n_tensors, n_kv = u64(), u64()
    found = {}
    for _ in range(n_kv):
        key = string()
        found[key] = value(u32())
        arch = found.get("general.architecture")
        if arch and arch + ".context_length" in found:
            print(found[arch + ".context_length"]); sys.exit(0)
except EOFError:
    pass
sys.exit(1)
PYGGUF
}

# The contexts to try for a model: those of the list no larger than its trained context, largest first;
# the smallest of the list when all are larger. An unknown trained context keeps 16384 as the ceiling.
contexts_for() {
    ceiling=${1:-16384}
    out=""
    for ctx in $contexts; do [ "$ctx" -le "$ceiling" ] && out="$out $ctx"; done
    [ -n "$out" ] || out=$(printf '%s\n' $contexts | sort -n | head -1)
    # shellcheck disable=SC2086
    set -- $out
    printf '%s\n' "$*"
}

# The weights that stay resident, in GiB, from a fit report: the hot set when the report separates a
# row-gathered table (Gemma E-series: that table is read by row and never resident), else the whole file.
resident_gib() {
    if printf '%s\n' "$1" | grep -q '^ *row-gathered'; then
        printf '%s\n' "$1" | awk '/^ *hot set/ { print ($4 == "GiB") ? $3 : 0; exit }'
    else
        printf '%s\n' "$1" | awk '/^ *weights/ { print ($3 == "GiB") ? $2 : 0; exit }'
    fi
}

# Writes $home/fits: "id<TAB>REPO:STEM<TAB>flags<TAB>resident GiB" for every model that fits, largest first.
list_fits() {
    runner=$1
    ram=$(total_ram_bytes)
    # The memory a model runs in, and the share of it the weights may take when none is given.
    card=$(card_bytes "$runner")
    if [ -n "$card" ]; then budget=$card; usual=0.75; within="this machine's graphics card's memory"
    else budget=$ram; usual=0.5; within="this machine's RAM"; fi
    case $share in
        '') share=$usual ;;
        0.[1-9]*|1|1.0) ;;
        *) note "DOJO_RUNNER_RAM_SHARE is '$share'; it is a share of the memory from 0.1 to 1. Using $usual."; share=$usual ;;
    esac
    half=$(awk -v b="$budget" -v s="$share" 'BEGIN { printf "%.2f", b * s / 1073741824 }')
    note "A model's resident weights must fit in $half GiB, $share of $within."
    : > "$home/fits.new"
    roster=$(roster_file)
    candidates "$roster" "$ram" > "$home/candidates" || { note "Runner's model roster could not be read."; exit 4; }
    if [ -n "$pin" ]; then
        # DOJO_RUNNER_MODEL: that row only, so only its head is fetched
        awk -v p="$pin" '$1 == p' "$home/candidates" > "$home/candidates.pin"
        mv "$home/candidates.pin" "$home/candidates"
        if [ ! -s "$home/candidates" ]; then
            note "DOJO_RUNNER_MODEL is '$pin', which is not a roster text model no larger than this machine's RAM."
            exit 3
        fi
        note "DOJO_RUNNER_MODEL names $pin; only it is asked about."
    fi
    while read -r id repo file path bytes parts; do
        # Runner's -hf matches the base name and keeps the folder, so a file in a folder is still REPO:STEM
        spelling="$repo:${file%.gguf}"
        if [ "$parts" -gt 1 ]; then
            # A split model: the head is part 1 only, so the roster's total is the resident size and no
            # verdict is asked; the default context and cache apply if it fits.
            resident=$(awk -v b="$bytes" 'BEGIN { printf "%.2f", b / 1073741824 }')
            if awk -v r="$resident" -v h="$half" 'BEGIN { exit !(r <= h) }'; then
                note "  $id: fits, $resident GiB in $parts parts, wired in"
                printf '%s\t%s\t%s\t%s\n' "$id" "$spelling" "-c 16384 --kv q8 --mlock" "$resident" >> "$home/fits.new"
            else
                note "  $id: $resident GiB in $parts parts, more than $share of $within"
            fi
            continue
        fi
        head="$home/heads/$(say "$repo/$path" | tr / -)"
        if [ ! -s "$head" ]; then
            # The first 16 MiB into a part file, by the file's path in its repository; it is a head only if
            # it starts with the GGUF magic. A failure is said as an error with what was asked for: the row
            # is listed and this machine cannot see it, which is not the same as it not fitting.
            if curl -fsL -r 0-16777215 -o "$head.part" "https://huggingface.co/$repo/resolve/main/$path" \
                && [ "$(head -c 4 "$head.part" 2>/dev/null)" = "GGUF" ]; then
                mv "$head.part" "$head"
            else
                rm -f "$head.part"
                note "error: $id: could not fetch the first 16 MiB of $repo/$path (resolve/main/$path); skipped"
                continue
            fi
        fi
        trained=$(trained_context "$head" || true)
        if [ -n "$trained" ] && [ "$trained" -lt "$floor" ]; then
            note "  $id: trained for a context of $trained, below the $floor a pi pane needs (pi keeps 4096 for itself); skipped"
            continue
        fi
        tried=$(contexts_for "$trained")
        first=${tried%% *}
        report=$("$runner" -m "$head" --info fit -c "$first" 2>/dev/null || true)
        resident=$(resident_gib "$report")
        if [ -z "$resident" ]; then
            rm -f "$head"; note "  $id: Runner could not read its head (removed), skipped"; continue
        fi
        if ! awk -v r="$resident" -v h="$half" 'BEGIN { exit !(r <= h) }'; then
            note "  $id: $resident GiB stay resident, more than $share of $within"
            continue
        fi
        [ -n "$trained" ] && note "  $id: trained for a context of $trained; trying $tried"
        flags=""
        for ctx in $tried; do
            [ "$ctx" = "$first" ] || report=$("$runner" -m "$head" --info fit -c "$ctx" 2>/dev/null || true)
            verdict=$(printf '%s\n' "$report" | sed -n 's/^ *verdict *//p' | head -1)
            if [ -n "$card" ]; then
                # With a card of its own memory, a context counts only with every layer on the GPU.
                on_gpu=$(printf '%s\n' "$verdict" | sed -n 's/.* \([0-9][0-9]*\) of \([0-9][0-9]*\) layers on the GPU.*/\1 \2/p')
                case $on_gpu in
                    '') ;;
                    *) [ "${on_gpu% *}" = "${on_gpu#* }" ] || continue ;;
                esac
            fi
            case $verdict in
                "FITS WITH --kv "*) kv=${verdict#FITS WITH --kv }; flags="-c $ctx --kv ${kv%% *}"; break ;;
                FITS*) flags="-c $ctx"; break ;;
            esac
        done
        if [ -n "$flags" ]; then
            note "  $id: fits, $resident GiB resident; Runner says $verdict"
        else
            ctx=$fallback_ctx
            flags="-c $ctx --kv q8"
            if [ -n "$card" ]; then note "  $id: fits, $resident GiB resident, wired in; no context has it whole on the GPU right now"
            else note "  $id: fits, $resident GiB resident, wired in; Runner's free-RAM verdict said it pages right now"; fi
        fi
        printf '%s\t%s\t%s\t%s\n' "$id" "$spelling" "$flags --mlock" "$resident" >> "$home/fits.new"
    done < "$home/candidates"
    # Largest resident weights first: what loads is the measure, not the file.
    sort -t "$(printf '\t')" -k4,4nr "$home/fits.new" > "$home/fits"
    rm -f "$home/fits.new"
}

# A server already on Runner's port (llama-server, Runner started by hand) is used by the pi panes as it is;
# this one steps aside rather than failing to bind.
taken() {
    curl -s -m 2 "http://127.0.0.1:$port/v1/models" 2>/dev/null | python3 -I -c '
import json, sys
m = (json.load(sys.stdin).get("data") or [{}])[0]
print(m.get("owned_by") or "a server", m.get("id") or "a model")' 2>/dev/null
}
if [ "$mode" != "--pick" ] && held=$(taken) && [ -n "$held" ]; then
    note "A server already answers on 127.0.0.1:$port (${held% *}, serving ${held#* }); the pi panes use it as it is."
    note "Stop it to let Runner serve."
    exit 5
fi
runner=$(find_runner)
# Runner no longer has a tray after 1.24: a binary whose help does not list --tray is not given one.
if [ -n "$tray" ] && ! "$runner" --help 2>/dev/null | grep -qE '^[[:space:]]+--tray[[:space:]]'; then tray=""; fi
# The local override, when there is one: ~/.dojo/runner/local, one key=value a line:
#   file=/path/to/model.gguf        the file to serve: an absolute path, and it must exist
#   args=-c 32768 --kv q8           Runner's serve arguments, split on whitespace and passed as words
#   env=NAME=VALUE NAME2=VALUE2     Runner's environment, NAME=VALUE tokens only
# Empty lines and lines starting with # are skipped. Nothing in it is evaluated by the shell: no expansion, no
# globbing, no command substitution. A key it does not know, a malformed line, an env token that is not NAME=VALUE,
# an argument the script sets itself, a file that is not there, or a relative path stops the start with the reason
# (exit 6). A roster choice beside it is never passed over silently: DOJO_RUNNER_MODEL set for this start conflicts
# with the override and stops the start (exit 6); a remembered choice (~/.dojo/runner/model) is not used while the
# override is in place, and a note says so.
# Optional context length chosen in Dojo's picker (~/.dojo/runner/context).
# Absent or empty keeps the automatic context chosen for the model.
chosen_ctx=""
if [ -s "$home/context" ]; then
    raw_ctx=$(head -1 "$home/context" | tr -d '[:space:]')
    case $raw_ctx in
        ''|*[!0-9]*) note "Ignoring invalid context '$raw_ctx' in $home/context." ;;
        *)
            if [ "$raw_ctx" -ge "$floor" ]; then
                chosen_ctx=$raw_ctx
            else
                note "Ignoring context $raw_ctx in $home/context (below minimum $floor)."
            fi
            ;;
    esac
fi

# Replaces -c/--ctx-size <n> in $1 with -c $2, or appends -c $2 when neither is present.
# Uses set -f so words are split on whitespace without globbing or shell evaluation.
apply_context_override() {
    [ -n "$2" ] || { printf '%s\n' "$1"; return; }
    set -f
    out=""
    replaced=0
    skip=0
    for w in $1; do
        if [ "$skip" -eq 1 ]; then
            skip=0
            continue
        fi
        case $w in
            -c|--ctx-size)
                out="${out:+$out }-c $2"
                replaced=1
                skip=1
                ;;
            -c=*|--ctx-size=*)
                out="${out:+$out }-c $2"
                replaced=1
                ;;
            *)
                out="${out:+$out }$w"
                ;;
        esac
    done
    [ "$replaced" -eq 1 ] || out="${out:+$out }-c $2"
    printf '%s\n' "$out"
}

local_conf="$home/local"
refuse_local() { note "$local_conf: $1; nothing is served (fix it, or remove the file to serve from the roster)."; exit 6; }
serve_local() {
    file="" args="" envs=""
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in ''|'#'*) continue ;; esac
        key=${line%%=*}
        [ "$key" != "$line" ] || refuse_local "'$line' is not key=value"
        value=${line#*=}
        case $key in
            file) file=$value ;;
            args) args=$value ;;
            env) envs=$value ;;
            *) refuse_local "unknown key '$key' (file, args and env are known)" ;;
        esac
    done < "$local_conf"
    [ -n "$file" ] || refuse_local "it names no file (a line file=/path/to/model.gguf)"
    if [ -n "$pin" ]; then
        note "DOJO_RUNNER_MODEL names the roster model $pin and the local override in $local_conf names $file: two models"
        note "asked for at once; nothing is served. Unset DOJO_RUNNER_MODEL to serve the file, or remove $local_conf to serve $pin."
        exit 6
    fi
    case $file in
        /*) ;;
        *) refuse_local "file= must be an absolute path (starting with /), and '$file' is not" ;;
    esac
    [ -f "$file" ] || refuse_local "it names $file, which is not there"
    if [ -s "$home/model" ]; then
        note "The remembered roster choice ($(head -1 "$home/model")) is not used while the local override in $local_conf is in place."
    fi
    set -f   # the words below are split on whitespace and never expanded
    for word in $args; do
        case $word in
            -m|--model|-hf|--hf|--serve|--port|--tray) refuse_local "args may not set $word; this script sets it" ;;
        esac
    done
    for pair in $envs; do
        name=${pair%%=*}
        case $name in
            ''|[0-9]*|*[!A-Za-z0-9_]*) refuse_local "env '$pair' is not NAME=VALUE" ;;
        esac
        [ "$name" != "$pair" ] || refuse_local "env '$pair' is not NAME=VALUE"
    done
    [ -z "$chosen_ctx" ] || args=$(apply_context_override "$args" "$chosen_ctx")
    serve="--serve --port $port${tray:+ $tray}"
    say "Serving $file${args:+ $args} (the local override in $local_conf)"
    [ -z "$envs" ] || note "Runner's environment from $local_conf: $envs"
    note "Runner's serve arguments: $serve${args:+ $args}"
    if [ "$mode" = "--pick" ]; then exit 0; fi
    # shellcheck disable=SC2086
    exec env $envs "$runner" -m "$file" $serve $args
}
if [ -e "$local_conf" ]; then serve_local; fi
list_fits "$runner"
[ -s "$home/fits" ] || { note "No roster model keeps its resident weights within $share of $within."; exit 3; }
chosen=""
if [ -z "$pin" ] && [ -s "$home/model" ]; then
    want=$(head -1 "$home/model")
    chosen=$(awk -F '\t' -v w="$want" '$2 == w { print; exit }' "$home/fits")
    [ -n "$chosen" ] || note "The chosen model ($want) does not fit this machine now; serving the largest that does."
fi
[ -n "$chosen" ] || chosen=$(head -1 "$home/fits")
spelling=$(printf '%s\n' "$chosen" | cut -f 2)
flags=$(printf '%s\n' "$chosen" | cut -f 3)
[ -z "$chosen_ctx" ] || flags=$(apply_context_override "$flags" "$chosen_ctx")
say "Serving $spelling $flags"
serve="--serve --port $port${tray:+ $tray}"
note "Runner's serve arguments: $serve $flags"
if [ "$mode" = "--pick" ]; then exit 0; fi
# shellcheck disable=SC2086
exec "$runner" -hf "$spelling" $serve $flags
