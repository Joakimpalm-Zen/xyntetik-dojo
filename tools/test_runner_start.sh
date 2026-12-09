#!/bin/sh
# The model pick against a stub runner, a stub Hub and GitHub, and a stub sysctl for the machine's RAM
# (runner-start.sh asks sysctl first, so the stub stands in on Linux too).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home"
cat > "$tmp/bin/runner" <<'STUB'
#!/bin/sh
# STUB_AVAIL is the RAM free right now, in GiB. The 30B file is a mixture of experts, Bolt an E-series
# model whose row-gathered table is never resident, Granite a dense 8B, Qwen3-4B small.
case "$*" in
    --version) echo "runner 0.0 (stub)"; exit 0 ;;
    # STUB_NO_TRAY: a Runner from after the tray was removed, whose help has no --tray.
    --help) echo "  --serve           serve the OpenAI-compatible API"
            [ -n "${STUB_NO_TRAY:-}" ] || echo "  --tray [off|auto]  bare: BE the desktop tray/menu-bar controller"
            exit 0 ;;
    # STUB_VRAM_BYTES: the machine has a graphics card with that much memory of its own. Without it the
    # stub is a machine whose GPU shares the RAM, as a Mac is.
    "--info caps")
        if [ -n "${STUB_VRAM_BYTES:-}" ]; then printf '{"gpu":{"backend":"cuda","unified_memory":false,"vram_bytes":%s}}\n' "$STUB_VRAM_BYTES"
        else printf '{"gpu":{"backend":"metal","unified_memory":true}}\n'; fi
        exit 0 ;;
    # what runner-start.sh executes to serve, said back so a test can read it
    *" --serve "*) echo "SERVE $*"; [ -z "${LOCAL_A:-}${LOCAL_B:-}" ] || echo "ENV LOCAL_A=${LOCAL_A:-} LOCAL_B=${LOCAL_B:-}"; exit 0 ;;
    *30B*) echo "  weights       16.33 GiB"; echo "  hot set       2.02 GiB  (only the routed experts a token actually uses)"
           echo "  verdict       FITS WITH --kv fp4 — a q8 cache is 0.12 GiB over; fp4 halves it again" ;;
    *Bolt*) echo "  weights       5.76 GiB"; echo "  hot set       2.97 GiB  (weights streamed per token)"
            echo "  row-gathered  2.79 GiB  (per-layer token embedding; read by row)"
            echo "  verdict       PAGES — 2.36 GiB over even with the smallest cache. Every token would page from disk." ;;
    *granite*" -c 32768") echo "  weights       4.90 GiB"; echo "  verdict       PAGES — 0.9 GiB over even with the smallest cache" ;;
    *granite*" -c 16384") echo "  weights       4.90 GiB"; echo "  verdict       FITS WITH --kv q8 — 0.4 GiB to spare at ctx 16384" ;;
    *merged-Q8_0*) echo "  weights       1.00 GiB"; echo "  verdict       FITS — 4.0 GiB to spare" ;;
    # STUB_SPLIT: how many of its layers the verdict has on the GPU, as "20 of 36".
    *) echo "  weights       2.40 GiB"; echo "  verdict       FITS — ${STUB_SPLIT:+$STUB_SPLIT layers on the GPU, }3.0 GiB to spare" ;;
esac
echo "  available RAM ${STUB_AVAIL:-6.00} GiB right now"
STUB
cat > "$tmp/bin/sysctl" <<'STUB'
#!/bin/sh
echo "${STUB_TOTAL_BYTES:-8589934592}"
STUB
cat > "$tmp/bin/curl" <<'STUB'
#!/bin/sh
out=""; url=""; head=0
while [ $# -gt 0 ]; do case $1 in -o) out=$2; shift ;; -I|-sI) head=1 ;; http*) url=$1 ;; esac; shift; done
case $url in
    *127.0.0.1:"${STUB_TAKEN_PORT:-8080}"/v1/models) [ -n "${STUB_PORT_TAKEN:-}" ] && printf '{"data":[{"id":"kolibri.gguf","owned_by":"llamacpp"}]}' || exit 7 ;;
    *127.0.0.1:*/v1/models) exit 7 ;;
    *releases/latest) [ $head = 1 ] && printf 'HTTP/2 302\r\nlocation: https://github.com/Joakimpalm-Zen/xyntetik-runner/releases/tag/v9.9.9\r\n\r\n' ;;
    *releases/latest/download/runner-*) cp "$STUB_RUNNER" "$out" ;;
    *releases/latest/download/SHA256SUMS)
        hash=$( (command -v sha256sum >/dev/null && sha256sum "$STUB_RUNNER" || shasum -a 256 "$STUB_RUNNER") | awk '{ print $1 }')
        printf '%s  runner-linux-x86_64\n%s  runner-macos-arm64\n%s *runner-windows-x86_64.exe\n' "$hash" "$hash" "$hash" > "$out" ;;
    *model-tiers.json) cat > "$out" <<'JSON'
{"rows": [
 {"id": "coder-30b", "tier": "tier2", "envelope": {"features": ["text"]}, "files": [{"repo": "Joakimpalm-Zen/Qwen3-Coder-30B-GGUF", "name": "Qwen3-Coder-30B-Q4_K_M.gguf", "bytes": 17000000000}]},
 {"id": "granite-8b", "tier": "tier2", "envelope": {"features": ["text", "tools:granite42"]}, "files": [{"repo": "ibm-granite/granite-4.2-8b-GGUF", "name": "granite-4.2-8b-Q4_K_M.gguf", "bytes": 5261000000}]},
 {"id": "bolt-e4b", "tier": "tier2", "envelope": {"features": ["text"]}, "files": [{"repo": "nvidia/NVIDIA-Nemotron-3.5-Bolt-E4B-4GB", "name": "Nemotron-3.5-Bolt-E4B-Q4_K_M.gguf", "bytes": 6180446208}]},
 {"id": "qwen3-4b", "tier": "tier2", "envelope": {"features": ["text"]}, "files": [{"repo": "bartowski/Qwen_Qwen3-4B-GGUF", "name": "Qwen_Qwen3-4B-Q4_K_M.gguf", "bytes": 2500000000}]},
 {"id": "mtp-head", "tier": "tier1", "envelope": {"features": ["mtp"]}, "files": [{"repo": "x/y", "name": "head.gguf", "bytes": 100}]},
 {"id": "split-20b", "tier": "tier1", "envelope": {"features": ["text"]}, "files": [{"repo": "x/Split-GGUF", "name": "Split-00001-of-00002.gguf", "bytes": 6500000000}, {"repo": "x/Split-GGUF", "name": "Split-00002-of-00002.gguf", "bytes": 6500000000}]},
 {"id": "no-bytes", "tier": "tier2", "envelope": {"features": ["text"]}, "files": [{"repo": "x/nb", "name": "nb.gguf"}]},
 {"id": "bad-head", "tier": "tier2", "envelope": {"features": ["text"]}, "files": [{"repo": "x/BadRepo", "name": "Bad.gguf", "bytes": 1000}]},
 {"id": "in-a-folder", "tier": "tier2", "envelope": {"features": ["text"]}, "files": [{"repo": "x/ToolUse", "name": "merged-Q8_0.gguf", "path": "merged/merged-Q8_0.gguf", "bytes": 1100000000}]},
 {"id": "gone-folder", "tier": "tier2", "envelope": {"features": ["text"]}, "files": [{"repo": "x/Gone", "name": "gone.gguf", "path": "old/gone.gguf", "bytes": 1000}]},
 {"id": "short-ctx", "tier": "tier2", "envelope": {"features": ["text"]}, "files": [{"repo": "x/Short", "name": "short.gguf", "bytes": 1500000000}]},
 {"id": "coming", "tier": "upcoming", "envelope": {"features": ["text"]}, "files": [{"repo": "x/z", "name": "z.gguf", "bytes": 100}]}
]}
JSON
        ;;
    *resolve/main/Bad*) printf '<html>captive portal</html>' > "$out" ;;
    # A file in a folder of its repository is there by its path; the bare name is a 404, as on the Hub.
    *ToolUse/resolve/main/merged/merged-Q8_0.gguf) printf 'GGUF' > "$out" ;;
    *ToolUse/resolve/main/*|*Gone/resolve/main/*) exit 22 ;;
    # A model trained for 8192: a real GGUF header, so the floor (D22) can read it and skip the model.
    *resolve/main/short*) python3 -I -c '
import struct, sys
def s(x): b = x.encode(); return struct.pack("<Q", len(b)) + b
out = b"GGUF" + struct.pack("<I", 3) + struct.pack("<QQ", 1, 2)
out += s("general.architecture") + struct.pack("<I", 8) + s("llama")
out += s("llama.context_length") + struct.pack("<I", 4) + struct.pack("<I", 8192)
open(sys.argv[1], "wb").write(out)' "$out" ;;
    # Granite's head is a real GGUF header: trained for a context of 32768, the tensor list cut off after.
    *resolve/main/granite*) python3 -I -c '
import struct, sys
def s(x): b = x.encode(); return struct.pack("<Q", len(b)) + b
out = b"GGUF" + struct.pack("<I", 3) + struct.pack("<QQ", 1, 3)
out += s("general.architecture") + struct.pack("<I", 8) + s("granite")
out += s("general.name") + struct.pack("<I", 8) + s("Granite 4.2 8B")
out += s("granite.context_length") + struct.pack("<I", 4) + struct.pack("<I", 32768)
open(sys.argv[1], "wb").write(out)' "$out" ;;
    *resolve/main/*) printf 'GGUF' > "$out" ;;
    *) exit 22 ;;
esac
STUB
chmod +x "$tmp/bin/runner" "$tmp/bin/curl" "$tmp/bin/sysctl"
# A comma-decimal locale must not change the arithmetic.
run() { env -u SSH_CONNECTION -u DOJO_RUNNER_TRAY LANG=sv_SE.UTF-8 LC_ALL=sv_SE.UTF-8 DOJO_RUNNER_HOME="$tmp/home" PATH="$tmp/bin:$PATH" sh "$here/runner-start.sh" --pick 2>"$tmp/log"; }
# The same, serving: the stub runner says back what it was started with.
serve() { env -u SSH_CONNECTION -u DOJO_RUNNER_TRAY LC_ALL=C DOJO_RUNNER_HOME="${SERVE_HOME:-$tmp/home}" PATH="$tmp/bin:$PATH" "$@" sh "$here/runner-start.sh" 2>"$tmp/log" | grep '^SERVE '; }
fail() { echo "$1"; cat "$tmp/log"; [ -f "$tmp/home/fits" ] && cat "$tmp/home/fits"; exit 1; }

# An 8 GiB machine with little free: the 30B file is larger than RAM and never asked; the dense 8B is over
# half of RAM; Bolt (resident 2.97 GiB) and Qwen3-4B fit; Bolt, the largest, is served wired in although
# Runner's free-RAM verdict says it pages now. The head and the adapter rows are not text models.
got=$(STUB_AVAIL=0.85 run)
want="Serving nvidia/NVIDIA-Nemotron-3.5-Bolt-E4B-4GB:Nemotron-3.5-Bolt-E4B-Q4_K_M -c 16384 --kv q8 --mlock"
[ "$got" = "$want" ] || fail "8 GiB pick: got '$got', want '$want'"
[ "$(cut -f 1 "$tmp/home/fits" | tr '\n' ' ')" = "bolt-e4b qwen3-4b in-a-folder " ] || fail "fits should list bolt-e4b, qwen3-4b, then the file in a folder"
# R10.28: the file in a folder is fetched by its path, its spelling stays REPO:STEM (Runner's -hf matches
# the base name and keeps the folder), and its head is kept under a flat name
grep -q "$(printf 'in-a-folder\tx/ToolUse:merged-Q8_0\t')" "$tmp/home/fits" || fail "the folder file's spelling is REPO:STEM"
[ -s "$tmp/home/heads/x-ToolUse-merged-merged-Q8_0.gguf" ] || fail "the folder file's head is kept under a flat name"
# a fetch that fails is an error line naming what was asked for, not a quiet skip
grep -q "error: gone-folder: could not fetch the first 16 MiB of x/Gone/old/gone.gguf" "$tmp/log" || fail "a failed fetch must be an error line with its path"
grep -q "granite-8b: 4.90 GiB stay resident, more than 0.5 of this machine's RAM" "$tmp/log" || fail "the 8B skip is missing from the log"
# D22: a model trained for less than a pi pane needs is skipped, and says why
grep -q "short-ctx: trained for a context of 8192, below the 16384 a pi pane needs (pi keeps 4096 for itself); skipped" "$tmp/log" || fail "a model trained for 8192 must be skipped by the floor"
grep -q "short-ctx" "$tmp/home/fits" && fail "a model below the floor must not be listed as fitting"
grep -q "coder-30b" "$tmp/log" && fail "the 30B file should not be asked about on an 8 GiB machine"
grep -q "latest release is v9.9.9" "$tmp/log" || fail "the latest release tag was not read"

# The picker's choice wins when it fits.
printf 'bartowski/Qwen_Qwen3-4B-GGUF:Qwen_Qwen3-4B-Q4_K_M\n' > "$tmp/home/model"
got=$(STUB_AVAIL=0.85 run)
want="Serving bartowski/Qwen_Qwen3-4B-GGUF:Qwen_Qwen3-4B-Q4_K_M -c 16384 --mlock"
[ "$got" = "$want" ] || fail "chosen model: got '$got', want '$want'"
printf 'nobody/nothing:none\n' > "$tmp/home/model"
got=$(STUB_AVAIL=0.85 run)
[ "$got" = "Serving nvidia/NVIDIA-Nemotron-3.5-Bolt-E4B-4GB:Nemotron-3.5-Bolt-E4B-Q4_K_M -c 16384 --kv q8 --mlock" ] || fail "a choice that does not fit should fall back"
grep -q "does not fit this machine now" "$tmp/log" || fail "the fallback note is missing"
rm -f "$tmp/home/model"

# A 16 GiB machine with 6 GiB free: the dense 8B is within half of RAM, its head says it was trained for
# 32768, so 32768 is the first context asked; it pages there, and Runner says it fits at 16384.
got=$(STUB_TOTAL_BYTES=17179869184 STUB_AVAIL=6.00 run)
want="Serving ibm-granite/granite-4.2-8b-GGUF:granite-4.2-8b-Q4_K_M -c 16384 --kv q8 --mlock"
[ "$got" = "$want" ] || fail "16 GiB pick: got '$got', want '$want'"
grep -q "granite-8b: trained for a context of 32768; trying 32768 16384" "$tmp/log" || fail "the trained context was not read from the head"
grep -q "coder-30b: 16.33 GiB stay resident, more than 0.5" "$tmp/log" || fail "the 30B skip is missing on 16 GiB"
grep -q "split-20b: 12.11 GiB in 2 parts, more than 0.5" "$tmp/log" || fail "the split model must be sized by the roster, not its first part"
# The same machine with three quarters of its RAM allowed: the 30B mixture (16.33 GiB over 12 GiB) is still
# out, and a context list is tried as given (32768 never asked), less what is below the floor (D22).
got=$(STUB_TOTAL_BYTES=17179869184 STUB_AVAIL=6.00 DOJO_RUNNER_RAM_SHARE=0.75 DOJO_RUNNER_CONTEXTS="16384 8192" run)
[ "$got" = "Serving ibm-granite/granite-4.2-8b-GGUF:granite-4.2-8b-Q4_K_M -c 16384 --kv q8 --mlock" ] || fail "share and contexts overrides: got '$got'"
grep -q "must fit in 12.00 GiB, 0.75 of this machine's RAM" "$tmp/log" || fail "the share note is missing"
grep -q "granite-8b: trained for a context of 32768; trying 16384" "$tmp/log" || fail "the context list override was not used"
grep -q "DOJO_RUNNER_CONTEXTS: 8192 is below the 16384 a pi pane needs; left out." "$tmp/log" || fail "a context below the floor must be dropped and named"
# Nothing at or above the floor left: the floor itself is tried.
got=$(STUB_TOTAL_BYTES=17179869184 STUB_AVAIL=6.00 DOJO_RUNNER_CONTEXTS="4096" run)
[ "$got" = "Serving ibm-granite/granite-4.2-8b-GGUF:granite-4.2-8b-Q4_K_M -c 16384 --kv q8 --mlock" ] || fail "only 4096 asked: got '$got'"
grep -q "granite-8b: trained for a context of 32768; trying 16384" "$tmp/log" || fail "the floor must stand in for an emptied list"
# An 8 GiB machine allowed 0.75: the dense 8B (4.90 GiB) is now in, and the largest resident wins.
got=$(STUB_AVAIL=0.85 DOJO_RUNNER_RAM_SHARE=0.75 run)
[ "$got" = "Serving ibm-granite/granite-4.2-8b-GGUF:granite-4.2-8b-Q4_K_M -c 16384 --kv q8 --mlock" ] || fail "8 GiB at 0.75: got '$got'"
# A share that is not a share is said and replaced by half.
got=$(STUB_AVAIL=0.85 DOJO_RUNNER_RAM_SHARE=all run)
grep -q "DOJO_RUNNER_RAM_SHARE is 'all'" "$tmp/log" || fail "a bad share must be named"
[ "$got" = "Serving nvidia/NVIDIA-Nemotron-3.5-Bolt-E4B-4GB:Nemotron-3.5-Bolt-E4B-Q4_K_M -c 16384 --kv q8 --mlock" ] || fail "a bad share must fall back to half: got '$got'"
grep -q "no-bytes" "$tmp/log" && fail "a row without sizes must be skipped silently"
# A split model that fits is served at the default context without a verdict; a head that is not GGUF is not kept.
got=$(STUB_TOTAL_BYTES=34359738368 STUB_AVAIL=20.00 run)
[ "$got" = "Serving x/Split-GGUF:Split-00001-of-00002 -c 16384 --kv q8 --mlock" ] || fail "32 GiB pick: got '$got'"
grep -q "error: bad-head: could not fetch the first 16 MiB of x/BadRepo/Bad.gguf" "$tmp/log" || fail "a head that is not GGUF must be an error line"
[ ! -e "$tmp/home/heads/x-BadRepo-Bad.gguf" ] || fail "a head that is not GGUF must not be kept"

# No runner on PATH: the release is downloaded, its checksum line found and matched, the binary used.
mkdir -p "$tmp/nobin"; cp "$tmp/bin/curl" "$tmp/bin/sysctl" "$tmp/nobin/"
got=$(STUB_RUNNER="$tmp/bin/runner" STUB_AVAIL=0.85 DOJO_RUNNER_HOME="$tmp/home" PATH="$tmp/nobin:/usr/bin:/bin" sh "$here/runner-start.sh" --pick 2>"$tmp/log")
[ "$got" = "Serving nvidia/NVIDIA-Nemotron-3.5-Bolt-E4B-4GB:Nemotron-3.5-Bolt-E4B-Q4_K_M -c 16384 --kv q8 --mlock" ] || fail "download path: got '$got'"
grep -q "Downloading Runner v9.9.9" "$tmp/log" || fail "the release was not downloaded"
grep -q "could not be downloaded" "$tmp/log" && fail "the checksum must match a line of the form 'hash  name'"
[ -x "$tmp/home/runner" ] || fail "the downloaded runner is not in place"
# D12: a Windows host, where Dojo runs this script in MSYS2 bash: the .exe asset, its checksum line (listed
# as binary, "hash *name"), kept as runner.exe and run from there.
mkdir -p "$tmp/winbin" "$tmp/winhome"; cp "$tmp/bin/curl" "$tmp/bin/sysctl" "$tmp/winbin/"
cat > "$tmp/winbin/uname" <<'STUB'
#!/bin/sh
case "$1" in -m) echo x86_64 ;; *) echo MSYS_NT-10.0-26100 ;; esac
STUB
chmod +x "$tmp/winbin/uname"
got=$(STUB_RUNNER="$tmp/bin/runner" STUB_AVAIL=0.85 DOJO_RUNNER_HOME="$tmp/winhome" PATH="$tmp/winbin:/usr/bin:/bin" sh "$here/runner-start.sh" --pick 2>"$tmp/log")
[ "$got" = "Serving nvidia/NVIDIA-Nemotron-3.5-Bolt-E4B-4GB:Nemotron-3.5-Bolt-E4B-Q4_K_M -c 16384 --kv q8 --mlock" ] || fail "Windows download path: got '$got'"
grep -q "Downloading Runner v9.9.9 (runner-windows-x86_64.exe)" "$tmp/log" || fail "a Windows host must fetch the .exe"
grep -q "could not be downloaded" "$tmp/log" && fail "the Windows checksum line ('hash *name') must match"
[ -x "$tmp/winhome/runner.exe" ] || fail "the Windows runner must be kept as runner.exe"
grep -q "at $tmp/winhome/runner.exe" "$tmp/log" || fail "the Windows runner must be run as runner.exe"
# A stop-gap runner in the Dojo folder is removed, never used.

# A server already on the port: the script steps aside and says who holds it; --pick still picks.
got=$(STUB_PORT_TAKEN=1 STUB_AVAIL=0.85 DOJO_RUNNER_HOME="$tmp/home" PATH="$tmp/bin:$PATH" sh "$here/runner-start.sh" 2>"$tmp/log") && fail "a taken port must stop the script"
grep -q "already answers on 127.0.0.1:8080 (llamacpp, serving kolibri.gguf)" "$tmp/log" || fail "the taken-port note is missing"
got=$(STUB_PORT_TAKEN=1 STUB_AVAIL=0.85 run)
[ "$got" = "Serving nvidia/NVIDIA-Nemotron-3.5-Bolt-E4B-4GB:Nemotron-3.5-Bolt-E4B-Q4_K_M -c 16384 --kv q8 --mlock" ] || fail "--pick with a taken port: got '$got'"

# Offline: the kept roster copy serves.
mv "$tmp/bin/curl" "$tmp/bin/curl.off"; printf '#!/bin/sh\nexit 6\n' > "$tmp/bin/curl"; chmod +x "$tmp/bin/curl"
got=$(STUB_AVAIL=0.85 run)
[ "$got" = "Serving nvidia/NVIDIA-Nemotron-3.5-Bolt-E4B-4GB:Nemotron-3.5-Bolt-E4B-Q4_K_M -c 16384 --kv q8 --mlock" ] || fail "offline pick: got '$got'"
grep -q "kept copy" "$tmp/log" || fail "the offline note is missing"

# The network again (a test above left the offline curl in place).
[ -f "$tmp/bin/curl.off" ] && mv "$tmp/bin/curl.off" "$tmp/bin/curl"
# D12: a Runner pane on another host. It serves on DOJO_RUNNER_PORT and checks that port, not 8080, for a
# server already there; started over ssh (SSH_CONNECTION) or with DOJO_RUNNER_TRAY=off it raises no tray.
spell="nvidia/NVIDIA-Nemotron-3.5-Bolt-E4B-4GB:Nemotron-3.5-Bolt-E4B-Q4_K_M"
got=$(STUB_AVAIL=0.85 serve env)
[ "$got" = "SERVE -hf $spell --serve --port 8080 -c 16384 --kv q8 --mlock" ] || fail "default serve: got '$got'"
got=$(STUB_AVAIL=0.85 serve env DOJO_RUNNER_PORT=18080 SSH_CONNECTION="203.0.113.2 50000 203.0.113.1 22")
[ "$got" = "SERVE -hf $spell --serve --port 18080 --tray off -c 16384 --kv q8 --mlock" ] || fail "over ssh: got '$got'"
grep -q "Runner's serve arguments: --serve --port 18080 --tray off" "$tmp/log" || fail "the serve arguments must be said"
got=$(STUB_AVAIL=0.85 serve env DOJO_RUNNER_TRAY=off)
[ "$got" = "SERVE -hf $spell --serve --port 8080 --tray off -c 16384 --kv q8 --mlock" ] || fail "DOJO_RUNNER_TRAY=off: got '$got'"
# A Runner without a tray has no --tray flag: it is not passed, over ssh or with DOJO_RUNNER_TRAY=off.
got=$(STUB_AVAIL=0.85 STUB_NO_TRAY=1 serve env DOJO_RUNNER_PORT=18080 SSH_CONNECTION="203.0.113.2 50000 203.0.113.1 22")
[ "$got" = "SERVE -hf $spell --serve --port 18080 -c 16384 --kv q8 --mlock" ] || fail "over ssh, no tray in Runner: got '$got'"
got=$(STUB_AVAIL=0.85 STUB_NO_TRAY=1 serve env DOJO_RUNNER_TRAY=off)
[ "$got" = "SERVE -hf $spell --serve --port 8080 -c 16384 --kv q8 --mlock" ] || fail "DOJO_RUNNER_TRAY=off, no tray in Runner: got '$got'"
# a server already on 8080 does not stop a Runner pane on 18080; one on 18080 does, and is named
got=$(STUB_AVAIL=0.85 STUB_PORT_TAKEN=1 serve env DOJO_RUNNER_PORT=18080)
[ "$got" = "SERVE -hf $spell --serve --port 18080 -c 16384 --kv q8 --mlock" ] || fail "8080 taken, serving on 18080: got '$got'"
if STUB_AVAIL=0.85 STUB_PORT_TAKEN=1 STUB_TAKEN_PORT=18080 serve env DOJO_RUNNER_PORT=18080 >/dev/null; then fail "a server on 18080 must stop the start"; fi
grep -q "A server already answers on 127.0.0.1:18080" "$tmp/log" || fail "the taken port must be named"
if serve env DOJO_RUNNER_PORT=80a >/dev/null; then fail "a bad port must stop the start"; fi
grep -q "DOJO_RUNNER_PORT is '80a'" "$tmp/log" || fail "a bad port must be named"

# A machine with 64 GiB of RAM and a graphics card with 4 GiB of its own: the memory a model runs in is the
# card's, and three quarters of it, 3 GiB. The dense 8B, well within half of the RAM, is over that and is
# not served: it would run split between the card and the CPU. Bolt is the largest that fits the card.
got=$(STUB_TOTAL_BYTES=68719476736 STUB_VRAM_BYTES=4294967296 STUB_AVAIL=40.00 run)
[ "$got" = "Serving nvidia/NVIDIA-Nemotron-3.5-Bolt-E4B-4GB:Nemotron-3.5-Bolt-E4B-Q4_K_M -c 16384 --kv q8 --mlock" ] || fail "card pick: got '$got'"
grep -q "must fit in 3.00 GiB, 0.75 of this machine's graphics card's memory" "$tmp/log" || fail "the card's share must be named"
grep -q "granite-8b: 4.90 GiB stay resident, more than 0.75 of this machine's graphics card's memory" "$tmp/log" || fail "the 8B must be left out for the card"
# A share given is a share of the card's memory there.
got=$(STUB_TOTAL_BYTES=68719476736 STUB_VRAM_BYTES=4294967296 STUB_AVAIL=40.00 DOJO_RUNNER_RAM_SHARE=0.5 run)
grep -q "must fit in 2.00 GiB, 0.5 of this machine's graphics card's memory" "$tmp/log" || fail "a given share is of the card's memory"
# With such a card a context counts only when Runner's verdict has every layer on the GPU: with some on
# the CPU the model is served at the smallest context instead, and the log says so.
printf 'bartowski/Qwen_Qwen3-4B-GGUF:Qwen_Qwen3-4B-Q4_K_M\n' > "$tmp/home/model"
got=$(STUB_TOTAL_BYTES=68719476736 STUB_VRAM_BYTES=4294967296 STUB_AVAIL=40.00 STUB_SPLIT="36 of 36" run)
[ "$got" = "Serving bartowski/Qwen_Qwen3-4B-GGUF:Qwen_Qwen3-4B-Q4_K_M -c 16384 --mlock" ] || fail "whole on the card: got '$got'"
got=$(STUB_TOTAL_BYTES=68719476736 STUB_VRAM_BYTES=4294967296 STUB_AVAIL=40.00 STUB_SPLIT="20 of 36" run)
[ "$got" = "Serving bartowski/Qwen_Qwen3-4B-GGUF:Qwen_Qwen3-4B-Q4_K_M -c 16384 --kv q8 --mlock" ] || fail "split with the CPU: got '$got'"
grep -q "qwen3-4b: fits, 2.40 GiB resident, wired in; no context has it whole on the GPU right now" "$tmp/log" || fail "a split must be said"
# A machine whose GPU shares the RAM is as before: the same verdict counts there.
got=$(STUB_AVAIL=0.85 STUB_SPLIT="20 of 36" run)
[ "$got" = "Serving bartowski/Qwen_Qwen3-4B-GGUF:Qwen_Qwen3-4B-Q4_K_M -c 16384 --mlock" ] || fail "shared memory: got '$got'"
rm -f "$tmp/home/model"

# DOJO_RUNNER_MODEL pins one roster id: it is served though a larger one fits, and only its head is fetched.
mkdir -p "$tmp/pinhome"
got=$(SERVE_HOME="$tmp/pinhome" STUB_AVAIL=0.85 serve env DOJO_RUNNER_MODEL=qwen3-4b)
[ "$got" = "SERVE -hf bartowski/Qwen_Qwen3-4B-GGUF:Qwen_Qwen3-4B-Q4_K_M --serve --port 8080 -c 16384 --mlock" ] || fail "pinned model: got '$got'"
[ "$(ls "$tmp/pinhome/heads")" = "bartowski-Qwen_Qwen3-4B-GGUF-Qwen_Qwen3-4B-Q4_K_M.gguf" ] || fail "only the pinned head may be fetched: $(ls "$tmp/pinhome/heads")"
if SERVE_HOME="$tmp/pinhome" STUB_AVAIL=0.85 serve env DOJO_RUNNER_MODEL=no-such-model >/dev/null; then fail "an unknown pin must stop the start"; fi
grep -q "DOJO_RUNNER_MODEL is 'no-such-model', which is not a roster text model" "$tmp/log" || fail "an unknown pin must be named"
# The local override: ~/.dojo/runner/local names one file, its arguments and its environment; the roster is not read.
mkdir -p "$tmp/lochome" "$tmp/models"
printf 'GGUF' > "$tmp/models/placeholder-model.gguf"
loc() { printf '%s\n' "$@" > "$tmp/lochome/local"; }
lserve() { env -u SSH_CONNECTION -u DOJO_RUNNER_TRAY LC_ALL=C DOJO_RUNNER_HOME="$tmp/lochome" PATH="$tmp/bin:$PATH" "$@" sh "$here/runner-start.sh" 2>"$tmp/log"; }
loc "# a comment and an empty line are skipped" "" "file=$tmp/models/placeholder-model.gguf" "args=-c 8192 --kv q8" "env=LOCAL_A=1 LOCAL_B=x=y"
got=$(STUB_AVAIL=0.85 lserve env | grep -E '^(SERVE|ENV) ')
want="SERVE -m $tmp/models/placeholder-model.gguf --serve --port 8080 -c 8192 --kv q8
ENV LOCAL_A=1 LOCAL_B=x=y"
[ "$got" = "$want" ] || fail "local override serve: got '$got'"
[ ! -e "$tmp/lochome/model-tiers.json" ] && [ ! -e "$tmp/lochome/fits" ] || fail "the local override must not read the roster"
grep -q "Runner's environment from $tmp/lochome/local: LOCAL_A=1 LOCAL_B=x=y" "$tmp/log" || fail "the override's environment must be said"
got=$(STUB_AVAIL=0.85 lserve env DOJO_RUNNER_TRAY=off sh "$here/runner-start.sh" --pick)
[ "$got" = "Serving $tmp/models/placeholder-model.gguf -c 8192 --kv q8 (the local override in $tmp/lochome/local)" ] || fail "local override --pick: got '$got'"
# Nothing is evaluated: a glob and a command substitution reach Runner as the words they are.
loc "file=$tmp/models/placeholder-model.gguf" 'args=-c 8192 * $(touch '"$tmp"'/ran)'
got=$(STUB_AVAIL=0.85 lserve env | grep -E '^(SERVE|ENV) ')
[ "$got" = "SERVE -m $tmp/models/placeholder-model.gguf --serve --port 8080 -c 8192 * \$(touch $tmp/ran)" ] || fail "args must pass as words: got '$got'"
[ ! -e "$tmp/ran" ] || fail "args must never be run as a command"
# Each refusal stops the start with its reason, and nothing is served in its place.
refused() {   # $1: the reason wanted in the log; the local file is already written
    if out=$(STUB_AVAIL=0.85 lserve env); then fail "refusal '$1': the start went on ($out)"; fi
    [ -z "$out" ] || fail "refusal '$1': something was served ($out)"
    grep -q "$1" "$tmp/log" || fail "refusal '$1': the reason is missing"
}
loc "file=$tmp/models/not-here.gguf"; refused "it names $tmp/models/not-here.gguf, which is not there"
loc "args=-c 8192"; refused "it names no file"
loc "file=$tmp/models/placeholder-model.gguf" "model=x"; refused "unknown key 'model'"
loc "file=$tmp/models/placeholder-model.gguf" "just words"; refused "'just words' is not key=value"
loc "file=$tmp/models/placeholder-model.gguf" "args=-c 8192 --port 9000"; refused "args may not set --port"
loc "file=$tmp/models/placeholder-model.gguf" "args=-hf x/y:z"; refused "args may not set -hf"
loc "file=$tmp/models/placeholder-model.gguf" "env=1BAD=x"; refused "env '1BAD=x' is not NAME=VALUE"
loc "file=$tmp/models/placeholder-model.gguf" "env=A-B=1"; refused "env 'A-B=1' is not NAME=VALUE"
loc "file=$tmp/models/placeholder-model.gguf" "env=NOVALUE"; refused "env 'NOVALUE' is not NAME=VALUE"
loc "file=$tmp/models/placeholder-model.gguf" 'env=$(touch '"$tmp"'/ran2)=1'; refused "is not NAME=VALUE"
[ ! -e "$tmp/ran2" ] || fail "env must never be run as a command"
loc "file=models/placeholder-model.gguf"; refused "file= must be an absolute path (starting with /), and 'models/placeholder-model.gguf' is not"
# A roster choice beside the override is never passed over silently. DOJO_RUNNER_MODEL for this start conflicts with
# it: nothing is served, in a start or a pick, and both are named.
loc "file=$tmp/models/placeholder-model.gguf"
if out=$(STUB_AVAIL=0.85 lserve env DOJO_RUNNER_MODEL=qwen3-4b); then fail "DOJO_RUNNER_MODEL beside the override must stop the start ($out)"; fi
[ -z "$out" ] || fail "DOJO_RUNNER_MODEL beside the override: something was served ($out)"
grep -q "DOJO_RUNNER_MODEL names the roster model qwen3-4b and the local override in $tmp/lochome/local names $tmp/models/placeholder-model.gguf" "$tmp/log" || fail "the conflict must name both"
grep -q "Unset DOJO_RUNNER_MODEL to serve the file, or remove $tmp/lochome/local to serve qwen3-4b" "$tmp/log" || fail "the conflict must say which to remove"
if STUB_AVAIL=0.85 lserve env DOJO_RUNNER_MODEL=qwen3-4b sh "$here/runner-start.sh" --pick >/dev/null; then fail "--pick must refuse the conflict too"; fi
grep -q "two models" "$tmp/log" || fail "--pick must say the conflict"
# A remembered choice is not used while the override is in place, and a note says so, in a start and a pick.
printf 'bartowski/Qwen_Qwen3-4B-GGUF:Qwen_Qwen3-4B-Q4_K_M\n' > "$tmp/lochome/model"
got=$(STUB_AVAIL=0.85 lserve env | grep -E '^(SERVE|ENV) ')
[ "$got" = "SERVE -m $tmp/models/placeholder-model.gguf --serve --port 8080" ] || fail "the override with a remembered choice: got '$got'"
grep -q "The remembered roster choice (bartowski/Qwen_Qwen3-4B-GGUF:Qwen_Qwen3-4B-Q4_K_M) is not used while the local override in $tmp/lochome/local is in place." "$tmp/log" || fail "the unused remembered choice must be noted"
got=$(STUB_AVAIL=0.85 lserve env sh "$here/runner-start.sh" --pick)
[ "$got" = "Serving $tmp/models/placeholder-model.gguf (the local override in $tmp/lochome/local)" ] || fail "--pick with a remembered choice: got '$got'"
grep -q "The remembered roster choice" "$tmp/log" || fail "--pick must note the unused remembered choice"
rm -f "$tmp/lochome/local" "$tmp/lochome/model"
# Context override (~/.dojo/runner/context): overrides -c for both roster models and local overrides.
# Unset SERVE_HOME explicitly because POSIX bash 3.2 (macOS /bin/sh) persists function-prefix assignments.
unset SERVE_HOME
printf '65536\n' > "$tmp/home/context"
got=$(SERVE_HOME="$tmp/home" STUB_AVAIL=0.85 serve env)
[ "$got" = "SERVE -hf $spell --serve --port 8080 -c 65536 --kv q8 --mlock" ] || fail "roster context override: got '$got'"
# Below-floor or invalid values in context are ignored cleanly.
printf '4096\n' > "$tmp/home/context"
got=$(SERVE_HOME="$tmp/home" STUB_AVAIL=0.85 serve env)
[ "$got" = "SERVE -hf $spell --serve --port 8080 -c 16384 --kv q8 --mlock" ] || fail "below-floor context must be ignored: got '$got'"
rm -f "$tmp/home/context"
# Context override also applies to ~/.dojo/runner/local args.
loc "file=$tmp/models/placeholder-model.gguf" "args=-c 167936 --kv q8 --kv-ring on"
printf '131072\n' > "$tmp/lochome/context"
got=$(STUB_AVAIL=0.85 lserve env | grep '^SERVE ')
[ "$got" = "SERVE -m $tmp/models/placeholder-model.gguf --serve --port 8080 -c 131072 --kv q8 --kv-ring on" ] || fail "local context override: got '$got'"
rm -f "$tmp/lochome/local" "$tmp/lochome/context"
echo "runner-start ok"
