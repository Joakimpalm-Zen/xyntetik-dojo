#!/bin/sh
# A plan holding pictures still opens, checks clean and takes a write in a build from before pictures,
# whose loader skips every name in items/<PROJECT>/ that does not end in .md.
# usage: Tests/cli/older-build.sh <bocka built before pictures> <bocka of this tree>
# (make older-build-check OLD=<path>). Works in a scratch folder of its own.
set -u
OLD=$1; NEW=$2
W=$(mktemp -d "${TMPDIR:-/tmp}/bocka-older.XXXXXX")
trap 'rm -rf "$W"' EXIT
# A Mac's caches folder is the real one whatever HOME says: the read index goes in the scratch folder.
export BOCKA_CONFIG_DIR="$W/config" BOCKA_LOCK_DIR="$W/locks" BOCKA_CACHE_DIR="$W/cache"
unset BOCKA_STORE BOCKA_ACTOR DOJO_PANE
T="$W/plan"
fails=0
fail() { fails=$((fails + 1)); echo "FAIL $1"; }

if "$OLD" --help 2>&1 | grep -q "bocka attach"; then echo "$OLD knows bocka attach: give a build from before pictures"; exit 2; fi
printf '\211PNG\r\n\032\n\000\000\000\rIHDR\000\000\000\001\000\000\000\001\010\006\000\000\000\037\025\304\211\000\000\000\rIDATx\234c\370\017\000\001\001\001\000\030\335\215\260\000\000\000\000IEND\256B`\202' > "$W/dot.png"
"$NEW" init "$T" --name Older >/dev/null && "$NEW" project new T "Test" --dir "$T" >/dev/null
P=$("$NEW" new --parent T --title "With a picture" --dir "$T" | tail -1)
"$NEW" attach "$P" "$W/dot.png" --caption "One dot" --dir "$T" >/dev/null || { echo "cannot attach with $NEW"; exit 1; }
F=$(ls "$T/items/T/$P/")

"$OLD" check "$T" 2>&1 | grep -q "0 errors, 0 warnings" || fail "the older build's check is not clean: $("$OLD" check "$T" 2>&1 | head -3)"
"$OLD" list --dir "$T" | grep -q "$P" || fail "the older build does not list $P"
"$OLD" show "$P" --dir "$T" | grep -qF "![One dot]($P/$F)" || fail "the older build does not show the line as text"
"$OLD" set "$P" title="Renamed by the older build" --dir "$T" --as older >/dev/null || fail "the older build cannot write the item"
[ -f "$T/items/T/$P/$F" ] || fail "the older build's write lost the picture"
"$NEW" check "$T" 2>&1 | grep -q "0 errors, 0 warnings" || fail "this build's check after the older write: $("$NEW" check "$T" 2>&1 | head -3)"
"$NEW" show "$P" --dir "$T" | grep -qF "(picture: items/T/$P/$F" || fail "this build lost the picture after the older write"

if [ "$fails" = 0 ]; then echo "older build: a plan with pictures opens, checks clean and takes a write"; else exit 1; fi
