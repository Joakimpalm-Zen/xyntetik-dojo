#!/bin/sh
# Command-line checks that need a real process: exit codes and the one-line reasons.
# usage: Tests/cli/checks.sh <bocka binary>. Works in a scratch folder of its own and never reads
# the configured plan.
set -u
B=$1
W=$(mktemp -d "${TMPDIR:-/tmp}/bocka-cli.XXXXXX")
# SSH needs a short socket path even when HOME or TMPDIR is deep.
cache=$(mktemp -d /tmp/bocka-cache.XXXXXX) || exit 1
export BOCKA_CACHE_DIR="$cache"
trap 'rm -rf "$W" "$cache"' EXIT
export BOCKA_CONFIG_DIR="$W/config"
export BOCKA_LOCK_DIR="$W/locks"
unset BOCKA_STORE BOCKA_ACTOR DOJO_PANE DOJO_TOKEN
T="$W/plan"
fails=0

# expect <name> <wanted exit code> <text the output must contain> -- <command...>
expect() {
  name=$1; code=$2; text=$3; shift 4
  out=$("$@" 2>&1); got=$?
  if [ "$got" != "$code" ] || ! printf '%s' "$out" | grep -qF -- "$text"; then
    fails=$((fails + 1))
    printf 'FAIL %s: exit %s (wanted %s), output:\n%s\n' "$name" "$got" "$code" "$out" | head -8
  fi
}
# refuse_raw <name> <text that must NOT appear> -- <command...>
without() {
  name=$1; text=$2; shift 3
  out=$("$@" 2>&1)
  if printf '%s' "$out" | grep -qF -- "$text"; then
    fails=$((fails + 1)); printf 'FAIL %s: output holds "%s":\n%s\n' "$name" "$text" "$out" | head -6
  fi
}

"$B" init "$T" --name Checks >/dev/null || { echo "cannot make a scratch plan"; exit 1; }
"$B" project new T "Test" --dir "$T" >/dev/null
"$B" new --parent T --title Seg --dir "$T" >/dev/null
"$B" new --parent T1 --title Cat --dir "$T" >/dev/null

expect "help exits 0"            0 "usage:"                 -- "$B" --help
# The version, as the Mac app's own file has it
VERSION=$(sed -n '/CFBundleShortVersionString/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' "$(dirname "$0")/../../packaging/Info.plist")
expect "the version is said"     0 "bocka $VERSION"         -- "$B" --version
# The session brief names the agent, its claims, what is ready and the rules with its name
"$B" claim T1.1 --as worker --dir "$T" >/dev/null
expect "prime lists the claim"   0 "Claimed by you (1)"     -- "$B" prime --as worker --dir "$T"
expect "prime carries the rules" 0 "bocka release ID --as worker" -- "$B" prime --as worker --dir "$T"
expect "prime asks who"          0 "Give --as <name>"       -- "$B" prime --dir "$T"
expect "prime refuses a bad limit" 1 "refused: bad limit"   -- "$B" prime --as worker --limit 0 --dir "$T"
expect "prime as json"           0 '"command":"prime"'      -- "$B" prime --json --as worker --dir "$T"
"$B" release T1.1 --as worker --dir "$T" >/dev/null
expect "help word exits 0"       0 "usage:"                 -- "$B" help
expect "no command exits 2"      2 "usage:"                 -- "$B"
expect "unknown command exits 2" 2 "usage:"                 -- "$B" frobnicate

: > "$W/afile"
expect  "init on a file"         1 "is a file, not a folder" -- "$B" init "$W/afile"
without "init on a file, no raw error" "Error Domain"        -- "$B" init "$W/afile"

expect "ready, unknown project"   1 "no project ZZ"  -- "$B" ready --project ZZ --dir "$T"
expect "waiting, unknown project" 1 "no project ZZ"  -- "$B" waiting --project ZZ --dir "$T"
expect "active, unknown project"  1 "no project ZZ"  -- "$B" active --project ZZ --dir "$T"
expect "list, unknown project"    1 "no project ZZ"  -- "$B" list --project ZZ --dir "$T"
expect "list, known project"      0 "T1.1"           -- "$B" list --project T --dir "$T"

expect "log, bad date"            1 "bad date"       -- "$B" log --since notadate --dir "$T"
expect "log, a day"               0 "create"         -- "$B" log --since 2020-01-01 --dir "$T"
expect "log, unknown item"        1 "no item NOPE"   -- "$B" log NOPE --dir "$T"
expect "log, known item"          0 "T1.1"           -- "$B" log T1.1 --dir "$T"

expect "note, plan without notes" 1 "has no notes"   -- "$B" note 3 --dir "$T"

expect "empty --as"              1 "--as needs a name" -- "$B" set T1.1 title=x --as "" --dir "$T"
expect "the title is unchanged"   0 "title: Cat"        -- "$B" show T1.1 --dir "$T"

# A segment with nothing under it is picked up like a leaf; one with items under it is a header.
"$B" new --parent T --title Alone --dir "$T" >/dev/null
expect  "an empty segment is ready"    0 "ready"        -- "$B" show T2 --dir "$T"
expect  "ready lists it"               0 "T2"           -- "$B" ready --project T --dir "$T"
without "ready leaves the header out"  "$(printf 'T1\t')" -- "$B" ready --project T --dir "$T"
expect  "an empty segment is claimed"  0 "claimed by a" -- "$B" claim T2 --as a --dir "$T"
expect  "and released"                 0 "released"     -- "$B" release T2 --dir "$T"
expect  "a header is not claimed"      1 "cannot be claimed" -- "$B" claim T1 --as a --dir "$T"

"$B" set T1.1 body="findme in the text" --dir "$T" >/dev/null
# The JSON a command prints is written by Bocka itself: text with a quote, a backslash, a tab and
# letters beyond ASCII comes out escaped as JSON asks, and reads back as it was.
"$B" set T1.1 body+="$(printf 'say "hi" to a\\b\tand to \303\245')" --dir "$T" >/dev/null
expect "json escapes what it must"  0 'say \"hi\" to a\\b\tand to '"$(printf '\303\245')"'\n"' -- "$B" show T1.1 --json --dir "$T"
expect "and a reader gets the text back" 0 "$(printf 'say "hi" to a\\b\tand to \303\245')" -- sh -c '"$1" show T1.1 --json --dir "$2" | python3 -c "import json,sys; print(json.load(sys.stdin)[\"item\"][\"body\"])"' sh "$B" "$T"
expect  "search finds the body"        0 "T1.1"          -- "$B" search findme --dir "$T"
expect  "search needs words"           2 "usage:"        -- "$B" search --dir "$T"
expect  "search, unknown project"      1 "no project ZZ" -- "$B" search x --project ZZ --dir "$T"
without "search with no match is empty" "T1"             -- "$B" search nothinghere --dir "$T"

# The owner's rule: no question without its picklist.
"$B" new --parent T --title Asks --dir "$T" >/dev/null
expect  "a question alone is refused"    1 "two to four options"  -- "$B" set T3 owner_decision="Which one?" --dir "$T"
expect  "and the message shows the form" 1 "owner_options="       -- "$B" set T3 owner_decision="Which one?" --dir "$T"
expect  "nothing was written"            0 "ready"                -- "$B" show T3 --dir "$T"
expect  "options need a question"        1 "no owner decision"    -- "$B" set T3 owner_options="Yes | No" --dir "$T"
expect  "one option is refused"          1 "two to four options"  -- "$B" set T3 owner_decision="Which one?" owner_options="Yes" --dir "$T"
expect  "five options are refused"       1 "two to four options"  -- "$B" set T3 owner_decision="Which?" owner_options="A | B | C | D | E" --dir "$T"
expect  "a bare owner marker is refused" 1 "two to four options"  -- "$B" set T3 markers=owner --dir "$T"
expect  "both in one write"              0 "owner decision set"   -- "$B" set T3 owner_decision="Which one?" owner_options="Yes, keep it :: it is free | No" --dir "$T"
expect  "options read back"              0 "owner_options: Yes, keep it :: it is free | No" -- "$B" show T3 --dir "$T"
expect  "the marker moved to format 4"   0 "format: 4"            -- cat "$T/bocka-store"
expect  "options cannot be emptied"      1 "two to four options"  -- "$B" set T3 owner_options= --dir "$T"
expect  "new options are taken"          0 "owner options set"    -- "$B" set T3 owner_options="Yes | No | Later" --dir "$T"
# Discuss is the owner's, in the app. What the coordinator reads of it is here.
sed -i.bak 's/^owner_options: .*/&\
owner_discuss: 2026-11-05: none of these, see me/' "$T/items/T/T3.md" && rm "$T/items/T/T3.md.bak"
expect  "waiting has a group for it"     0 "the owner wants to discuss (1)" -- "$B" waiting --dir "$T"
expect  "with the comment"               0 "none of these, see me"          -- "$B" waiting --dir "$T"
expect  "show says it"                   0 "(the owner wants to discuss, 2026-11-05: none of these, see me)" -- "$B" show T3 --dir "$T"
expect  "it is not in what is owed"      0 "needs the owner (0)"            -- "$B" waiting --dir "$T"
expect  "new options clear it"           0 "owner options set"  -- "$B" set T3 owner_options="Yes | No" --dir "$T"
without "and it is gone"                 "owner_discuss"        -- "$B" show T3 --dir "$T"
expect  "owner_decision= clears both"    0 "owner decision cleared" -- "$B" set T3 owner_decision= --dir "$T"
without "nothing is left"                "owner_options"          -- "$B" show T3 --dir "$T"
# Done and Problem are the owner's, in the app. What the coordinator reads of a problem is here.
"$B" set T3 owner_action="Look at the header" --dir "$T" >/dev/null
sed -i.bak 's/^owner_action: .*/owner_problem: 2026-11-05: the header is still pale/' "$T/items/T/T3.md" && rm "$T/items/T/T3.md.bak"
expect  "waiting has a group for a problem" 0 "the owner reported a problem (1)" -- "$B" waiting --dir "$T"
expect  "with what went wrong"              0 "the header is still pale"         -- "$B" waiting --dir "$T"
expect  "show says it"                      0 "(the owner reported a problem, 2026-11-05: the header is still pale)" -- "$B" show T3 --dir "$T"
expect  "the item is back with the agents"  0 "T3"                               -- "$B" ready --project T --dir "$T"
expect  "a problem is not typed here"       1 "only the owner reports a problem" -- "$B" set T3 owner_problem="made up" --dir "$T"
expect  "owner_problem= clears it"          0 "owner problem cleared"            -- "$B" set T3 owner_problem= --dir "$T"
without "and it is gone"                    "owner_problem"                      -- "$B" show T3 --dir "$T"

expect "rename the plan"          0 "now called Checks two" -- "$B" rename "Checks two" --dir "$T"
expect "the name is kept"         0 "name: Checks two"      -- "$B" where --dir "$T"
expect "an empty name"            1 "one line of text"      -- "$B" rename "" --dir "$T"

# An import replaces a previous read-only import and never a plan that can be edited.
printf '## R1 - One\n' > "$W/plan.md"
expect "import into an editable plan" 1 "can be edited" -- "$B" import "$W/plan.md" --out "$T"
expect "the plan is still there"      0 "T1.1"          -- "$B" list --dir "$T"
expect "first import"                 0 "imported"      -- "$B" import "$W/plan.md" --out "$W/import"
expect "second import replaces it"    0 "imported"      -- "$B" import "$W/plan.md" --out "$W/import"

# A plan on another machine: every command runs on the plan's host, over ssh. A script stands in for
# ssh: it runs the host's command line here, with a config and a lock folder of the host's own and
# none of this side's environment, so nothing but the request can cross.
H="$W/host"; mkdir -p "$H/bin" "$H/home"
ln -s "$(cd "$(dirname "$B")" && pwd)/$(basename "$B")" "$H/bin/bocka"
{
  echo '#!/bin/sh'
  echo 'for last; do :; done'
  echo "printf '%s\\n' \"\$*\" >> \"$W/ssh-calls\""
  echo "exec env -i HOME=\"$H/home\" PATH=\"$H/bin:/usr/bin:/bin\" BOCKA_CONFIG_DIR=\"$H/config\" BOCKA_LOCK_DIR=\"$H/locks\" BOCKA_CACHE_DIR=\"$H/cache\" sh -c \"\$last\""
} > "$W/ssh-standin"
chmod +x "$W/ssh-standin"
onhost() { env -i HOME="$H/home" PATH="$H/bin:/usr/bin:/bin" BOCKA_CONFIG_DIR="$H/config" BOCKA_LOCK_DIR="$H/locks" BOCKA_CACHE_DIR="$H/cache" "$B" "$@"; }
onhost init "$H/plan" --name Hosted >/dev/null
onhost project new T "Test" --dir "$H/plan" >/dev/null
C="$W/client-config"
client() { env BOCKA_SSH="$W/ssh-standin" BOCKA_CONFIG_DIR="$C" BOCKA_LOCK_DIR="$W/client-locks" "$B" "$@"; }
expect "use, a plan that is not there"    1 "has no plan folder"          -- client use "ssh://tester@host.example.org$H/nothing"
expect "and the choice is not kept"       0 "none"                        -- sh -c 'test ! -e "$1" && echo none' sh "$C/store"
expect "use, a plan on another machine"   0 "using Hosted on host.example.org" -- client use "ssh://tester@host.example.org$H/plan"
expect "where names it"                   0 "ssh://tester@host.example.org$H/plan" -- client where
expect "where reads its name there"       0 "name: Hosted"                -- client where
expect "a write runs on the host"         0 "T1"                          -- client new --parent T --title "From the client" --as laptop
expect "and is in the host's folder"      0 "From the client"             -- onhost show T1 --dir "$H/plan"
expect "under the name given here"        0 "laptop"                      -- onhost log T1 --dir "$H/plan"
expect "a read comes back whole"          0 '"command":"list"'            -- client list --json
expect "the name of this side travels"    0 "T1 claimed by desk"          -- env BOCKA_ACTOR=desk BOCKA_SSH="$W/ssh-standin" BOCKA_CONFIG_DIR="$C" "$B" claim T1
expect "a refusal keeps its code and reason" 1 "already claimed by desk"  -- client claim T1 --as other
expect "words stay data on the way"       0 "T1 edited"                   -- client set T1 'body+=a line; $(touch '"$W"'/owned) `id`' --as laptop
without "and nothing ran them"               "owned"                       -- ls "$W"
expect "a file of this machine stays here" 1 "attach reads a picture from this machine" -- client attach T1 "$W/afile" --caption x
expect "a folder named here is local"     0 "T1.1"                        -- client list --project T --dir "$T"
expect "a second plan by --dir"           0 "From the client"             -- env BOCKA_SSH="$W/ssh-standin" BOCKA_CONFIG_DIR="$W/none" "$B" show T1 --dir "ssh://tester@host.example.org$H/plan"
expect "or by BOCKA_STORE"                0 "From the client"             -- env BOCKA_STORE="ssh://tester@host.example.org$H/plan" BOCKA_SSH="$W/ssh-standin" BOCKA_CONFIG_DIR="$W/none" "$B" show T1
# A plan named as the command's own argument is named as --dir names it: check <folder> checks that
# folder HERE, whatever plan is chosen, and never asks another machine for the same path.
HERE=$("$B" check "$T" | grep " items, ")
THERE=$(onhost check "$H/plan" | grep " items, ")
: > "$W/ssh-calls"
expect "check <folder> checks the folder here" 0 "$HERE"                  -- client check "$T"
expect "and asks no other machine"        0 "0"                           -- sh -c "wc -l < '$W/ssh-calls' | tr -d ' '"
expect "as check --dir <folder> does"     0 "$HERE"                       -- client check --dir "$T"
expect "check alone is the chosen plan's" 0 "$THERE"                      -- client check
expect "check <address> is that plan's"   0 "$THERE"                      -- env BOCKA_SSH="$W/ssh-standin" BOCKA_CONFIG_DIR="$W/none" "$B" check "ssh://tester@host.example.org$H/plan"
# The folder is found among the command's words wherever it stands: --source takes a value, which is
# not the folder. With a local folder named, --source reads a file of this same machine and is not refused.
without "the folder after --source is the plan" "Run it there"             -- client check --source "$W/no-such-plan.md" "$T"
without "and before it"                     "Run it there"                 -- client check "$T" --source "$W/no-such-plan.md"
expect "--source alone is still refused for a plan elsewhere" 1 "Run it there" -- client check --source "$W/no-such-plan.md"
mkdir -p "$W/afolder"
expect "a folder that is no plan says so of this machine" 1 "$W/afolder is not a plan folder" -- client check "$W/afolder"
expect "this side opens no lock of its own" 0 "none"                      -- sh -c 'test ! -e "$1" && echo none' sh "$W/client-locks"
expect "a host that is away"            255 "cannot reach the plan's host host.example.org" -- env BOCKA_SSH=false BOCKA_CONFIG_DIR="$C" "$B" ready
expect "an address ssh could misread"     2 "not a host name"             -- client use "ssh://-oProxyCommand=x/plan"
expect "remote, another version's request" 0 "bring both machines to the same version" -- sh -c "printf '%s\n' '{\"protocol\":99,\"do\":\"run\",\"plan\":\"$H/plan\",\"argv\":[\"ready\"]}' | '$B' remote"
expect "remote never chooses a plan"      0 "use is not run for another machine" -- sh -c "printf '%s\n' '{\"protocol\":1,\"do\":\"run\",\"plan\":\"$H/plan\",\"argv\":[\"use\",\"/x\"]}' | '$B' remote"
expect "one login's options are asked for" 0 "ControlMaster=auto"         -- tail -1 "$W/ssh-calls"
# The copy: this machine's read-only copy of the plan, filled over one login, each file checked.
client() { env BOCKA_SSH="$W/ssh-standin" BOCKA_CONFIG_DIR="$C" BOCKA_LOCK_DIR="$W/client-locks" BOCKA_CACHE_DIR="$W/client-cache" "$B" "$@"; }
away() { env BOCKA_SSH=false BOCKA_CONFIG_DIR="$C" BOCKA_LOCK_DIR="$W/client-locks" BOCKA_CACHE_DIR="$W/client-cache" "$B" "$@"; }
expect "where, before a copy"             0 "copy: none on this machine"  -- client where
expect "away with no copy, a read fails"  255 "cannot reach the plan's host" -- away list
: > "$W/ssh-calls"
expect "copy fills it"                    0 "0 removed (bocka-store, items/T/T.md, items/T/T1.md, log/" -- client copy
expect "over one login"                   0 "1"                           -- sh -c "wc -l < '$W/ssh-calls' | tr -d ' '"
COPY=$(client where | sed -n 's/^copy: \(.*\), filled .*/\1/p')
expect "where names the copy"             0 "$W/client-cache/copies/"     -- client where
# The copy's two times: "filled" for the last fetch, "last checked" for the host's last word that the
# copy is as it has the plan. Any answer of the host's is such a word, whoever asked: the where above
# asked it for the plan's name. A fill that finds nothing to fetch leaves the fetch's time as it was.
expect "a host's answer is a check"       0 "last checked with the host"  -- client where
FILLED=$(client where | sed -n 's/^copy: .*, filled \([^,]*\).*/\1/p')
sleep 1
expect "a fill with nothing to fetch"     0 "0 fetched, 0 removed"        -- client copy
expect "keeps the fetch's time"           0 "filled $FILLED, last checked" -- client where
expect "the copy holds the plan"          0 "From the client"             -- env BOCKA_CONFIG_DIR="$W/none" "$B" show T1 --dir "$COPY"
expect "and refuses a write"              1 "READONLY"                    -- env BOCKA_CONFIG_DIR="$W/none" BOCKA_LOCK_DIR="$W/client-locks" "$B" set T1 title=x --dir "$COPY"
onhost new --parent T --title "Made on the host" --dir "$H/plan" >/dev/null
expect "a second fill names what changed" 0 "2 fetched, 0 removed (items/T/T2.md, log/" -- client copy
onhost new --parent T --title "One more on the host" --dir "$H/plan" >/dev/null
expect "and the log by what it grew"      0 "grew by"                     -- client copy
expect "and has the new item"             0 "Made on the host"            -- env BOCKA_CONFIG_DIR="$W/none" "$B" show T2 --dir "$COPY"
expect "away, a read answers from the copy" 0 "Made on the host"          -- away show T2
expect "and says so"                      0 "Answered from this machine's copy, filled" -- away list
expect "away, a write is refused"       255 "cannot reach the plan's host" -- away set T2 title=x --as laptop
expect "away, a claim is not a read"    255 "cannot reach the plan's host" -- away ready --claim --as laptop
expect "away, where still answers"        0 "name: not read"              -- away where
expect "copy, of a plan on this machine"  1 "A copy is of a plan on another one" -- "$B" copy --dir "$T"
# A window on a copy sends its writes as requests: one operation, done on the host as the owner's.
apply() { printf '%s\n' "{\"protocol\":1,\"do\":\"apply\",\"plan\":\"$H/plan\",\"argv\":[],\"actor\":\"owner\",\"request\":$1}" | onhost remote; }
expect "remote applies a window's request" 0 '"change":'                  -- apply '{"setHold":{"id":"T2","reason":"asked from a window"}}'
expect "on the host's folder, as the owner" 0 "asked from a window"       -- onhost show T2 --dir "$H/plan"
expect "a refusal is the mutation layer's own" 0 '"denied":"no item T99"' -- apply '{"release":{"id":"T99"}}'
expect "an edit against a file that changed is refused" 0 'was changed on the plan' -- sh -c "printf '%s\n' '{\"protocol\":1,\"do\":\"apply\",\"plan\":\"$H/plan\",\"argv\":[],\"actor\":\"owner\",\"based\":{\"items/T/T2.md\":\"0000\"},\"request\":{\"setHold\":{\"id\":\"T2\",\"reason\":\"over an older file\"}}}' | env -i HOME='$H/home' PATH='$H/bin:/usr/bin:/bin' BOCKA_CONFIG_DIR='$H/config' BOCKA_LOCK_DIR='$H/locks' '$B' remote"
without "and the host's file is as it was"   "over an older file"          -- onhost show T2 --dir "$H/plan"

# A temp file an interrupted write left: check says how old it is, and removes one of Bocka's own
# naming once it is a day old. A younger one may be a write in progress, and a file that only looks
# like one is not Bocka's to remove.
: > "$T/items/T/.38ADC8CA-48BB-4274-9C44-2157C84F6DFB.tmp"
: > "$T/items/T/.11111111-2222-4333-8444-555555555555.tmp"
: > "$T/items/T/.looks-alike.tmp"
touch -t 202001010000 "$T/items/T/.38ADC8CA-48BB-4274-9C44-2157C84F6DFB.tmp" "$T/items/T/.looks-alike.tmp"
expect "check removes an old temp file and says so" 0 "removed: items/T/.38ADC8CA-48BB-4274-9C44-2157C84F6DFB.tmp, a temp file an interrupted write left" -- "$B" check "$T"
expect "it is gone"                       0 "none"                        -- sh -c 'test ! -e "$1" && echo none' sh "$T/items/T/.38ADC8CA-48BB-4274-9C44-2157C84F6DFB.tmp"
expect "a young one stays, with its age"  0 ".11111111-2222-4333-8444-555555555555.tmp, under a minute old" -- "$B" check "$T"
expect "one that only looks alike stays"  0 ".looks-alike.tmp"            -- "$B" check "$T"
without "and nothing is removed twice"       "removed:"                    -- "$B" check "$T"
rm "$T/items/T/.11111111-2222-4333-8444-555555555555.tmp" "$T/items/T/.looks-alike.tmp"

# Writers that arrive together all get in: a command that finds the file changed under it reloads and
# tries again, so nobody is told to rerun what they typed.
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  ( "$B" new --parent T1.1 --title "par $i" --dir "$T" > "$W/par-$i.out" 2>&1 ) &
done
wait
made=$(cat "$W"/par-*.out | grep -c '^T1\.1\.[0-9]*$')
unique=$(cat "$W"/par-*.out | grep '^T1\.1\.[0-9]*$' | sort -u | wc -l | tr -d ' ')
if [ "$made" != 20 ] || [ "$unique" != 20 ]; then
  fails=$((fails + 1)); echo "FAIL 20 parallel creates: $made made, $unique distinct IDs"; cat "$W"/par-*.out | grep -v '^T1' | sort | uniq -c | head -3
fi
both=0
for i in 1 2 3 4 5 6 7 8 9 10; do
  ( "$B" set T1.1.1 hold="h$i" --dir "$T" > "$W/a.out" 2>&1 ) &
  ( "$B" set T1.1.1 title="new $i" --dir "$T" > "$W/b.out" 2>&1 ) &
  wait
  if grep -q "^hold: h$i" "$T/items/T/T1.1.1.md" && grep -q "^title: new $i" "$T/items/T/T1.1.1.md"; then both=$((both + 1)); fi
done
if [ "$both" != 10 ]; then fails=$((fails + 1)); echo "FAIL two writers on one item: both changes kept in $both of 10 rounds"; cat "$W/a.out" "$W/b.out"; fi
expect "the plan is sound after the races" 0 "0 errors" -- "$B" check "$T"

# body= has wiped text by being read as an add: 7,214 characters to 255 on a real plan.
X=$("$B" new --parent T1 --title Text --dir "$T")
LONG="one two three four five six seven eight nine ten"
"$B" set "$X" body="$LONG" --dir "$T" >/dev/null
expect  "body+= adds"                    0 ""$X" edited"       -- "$B" set "$X" "body+=the addition" --dir "$T"
expect  "the old text stays"             0 "$LONG"             -- "$B" show "$X" --dir "$T"
expect  "the addition is there"          0 "the addition"      -- "$B" show "$X" --dir "$T"
expect  "body+= needs its text"          1 "body+= needs its text" -- "$B" set "$X" "body+=  " --dir "$T"
expect  "a body= that drops the text"    1 "keeps 0%"          -- "$B" set "$X" body="something else entirely" --dir "$T"
expect  "the refusal names the add"      1 "body+="            -- "$B" set "$X" body="something else entirely" --dir "$T"
expect  "the refusal names the replace"  1 "replace_body="     -- "$B" set "$X" body="something else entirely" --dir "$T"
expect  "an empty body= is refused too"  1 "keeps 0%"          -- "$B" set "$X" body= --dir "$T"
expect  "and the text is untouched"      0 "$LONG"             -- "$B" show "$X" --dir "$T"
expect  "a body= that edits passes"      0 ""$X" edited"       -- "$B" set "$X" body="$LONG eleven" --dir "$T"
expect  "one body field at a time"       1 "one of body="      -- "$B" set "$X" body=x "body+=y" --dir "$T"
expect  "replace_body= replaces"         0 ""$X" edited"       -- "$B" set "$X" replace_body="all new" --dir "$T"
without "and the old text is gone"       "$LONG"               -- "$B" show "$X" --dir "$T"
expect  "replace_body= empties"          0 ""$X" edited"       -- "$B" set "$X" replace_body= --dir "$T"
for i in 1 2 3 4 5 6 7 8; do ( "$B" set "$X" "body+=writer$i" --dir "$T" >/dev/null 2>&1 ) & done
wait
kept=0
for i in 1 2 3 4 5 6 7 8; do "$B" show "$X" --dir "$T" | grep -q "writer$i" && kept=$((kept + 1)); done
if [ "$kept" != 8 ]; then fails=$((fails + 1)); echo "FAIL eight writers adding to one body: $kept kept"; fi
expect "the plan is sound after the additions" 0 "0 errors" -- "$B" check "$T"

# Notes can be edited. The words of the command must not take a lookup's place: a note can be titled
# with them.
mkdir -p "$T/notes"
printf -- '---\ntitle: Old title\nsource_lines: 1-2\n---\none two three four five six\n' > "$T/notes/01-old-title.md"
printf -- '---\ntitle: set the clocks\n---\nclock text\n' > "$T/notes/02-set-the-clocks.md"
printf -- '---\ntitle: retire the box\n---\nbox text\n' > "$T/notes/03-retire-the-box.md"
expect  "note set renames"               0 "note 01 edited"    -- "$B" note set 1 title="New title" --as a --dir "$T"
expect  "the new title lists"            0 "New title"         -- "$B" notes --dir "$T"
expect  "the file keeps its name"        0 "New title"         -- cat "$T/notes/01-old-title.md"
expect  "the source fields stay"         0 "source_lines: 1-2" -- cat "$T/notes/01-old-title.md"
expect  "the old name still finds it"    0 "one two"           -- "$B" note old-title --dir "$T"
expect  "note set adds"                  0 "note 01 edited"    -- "$B" note set 1 "body+=the addition" --dir "$T"
expect  "the old text stays"             0 "one two three"     -- "$B" note 1 --dir "$T"
expect  "the addition is there"          0 "the addition"      -- "$B" note 1 --dir "$T"
expect  "a body= that drops the text"    1 "keeps 0%"          -- "$B" note set 1 body="something else" --dir "$T"
expect  "the refusal names the note"     1 "note 01"           -- "$B" note set 1 body="something else" --dir "$T"
expect  "replace_body= replaces"         0 "note 01 edited"    -- "$B" note set 1 replace_body="all new" --dir "$T"
without "and the old text is gone"       "one two three"       -- "$B" note 1 --dir "$T"
expect  "the log has the note, by stem"  0 "01-old-title"      -- "$B" log 01-old-title --dir "$T"
expect  "and names the field"            0 "title: Old title to New title" -- "$B" log 01-old-title --dir "$T"
expect  "and who did it"                 0 " a edit_note"      -- "$B" log 01-old-title --dir "$T"
expect  "one body field at a time"       1 "one of body="      -- "$B" note set 1 body=x "body+=y" --dir "$T"
expect  "only a note's fields"           1 "cannot set size"   -- "$B" note set 1 size=M --dir "$T"
expect  "an unknown note is refused"     1 "no note matches"   -- "$B" note set zzz title=x --dir "$T"
expect  "several notes are refused"      1 "notes match"       -- "$B" note set the title=x --dir "$T"
expect  "not key=value"                  2 "not key=value"     -- "$B" note set 1 title --dir "$T"
expect  "the word set is still a lookup" 0 "clock text"        -- "$B" note set --dir "$T"
expect  "a title with it is a lookup"    0 "clock text"        -- "$B" note "set the clocks" --dir "$T"
expect  "the word retire is a lookup"    0 "box text"          -- "$B" note retire --dir "$T"
expect  "a title with it is a lookup"    0 "box text"          -- "$B" note "retire the box" --dir "$T"
expect  "two words stay a usage error"   2 "usage:"            -- "$B" note set clocks --dir "$T"
expect  "--as is for writes"             2 "usage:"            -- "$B" note 1 --as a --dir "$T"
expect "the plan is sound after the note edits" 0 "0 errors" -- "$B" check "$T"

# A retired note leaves every view, and its file stays. The number is the only way to name it: a
# word after retire stays what it was, a usage error, so a lookup cannot turn into a retire.
expect  "text does not retire"           2 "usage:"            -- "$B" note retire box --dir "$T"
expect  "and the note is still there"    0 "box text"          -- "$B" note 3 --dir "$T"
expect  "an unknown number is refused"   1 "no note 9"         -- "$B" note retire 9 --dir "$T"
expect  "note retire"                    0 "note 03 retired"   -- "$B" note retire 3 --as a --dir "$T"
without "it leaves the list"             "retire the box"      -- "$B" notes --dir "$T"
expect  "its file is kept"               0 "box text"          -- cat "$T/notes/retired/03-retire-the-box.md"
expect  "the log has it"                 0 " a retire_note"    -- "$B" log 03-retire-the-box --dir "$T"
expect  "a second retire is refused"     1 "no note 3"         -- "$B" note retire 3 --dir "$T"
expect "the plan is sound after the retire" 0 "0 errors" -- "$B" check "$T"
without "and warns of nothing new"       "retired"             -- "$B" check "$T"

# A claim nobody renews is flagged and never released. Its clock is in the log, so the test moves
# the log's time back, and the item's file stays as it is.
L=$("$B" new --parent T1 --title Lease --dir "$T")
age_the_log() {
  for f in "$T"/log/*.jsonl; do sed 's/"time":"[^"]*"/"time":"2020-01-01T00:00:00Z"/' "$f" > "$f.tmp" && mv "$f.tmp" "$f"; done
}
expect  "a bad ttl is refused"           1 "bad ttl"           -- "$B" claim "$L" --ttl soon --as a --dir "$T"
expect  "a zero ttl is refused"          1 "bad ttl"           -- "$B" claim "$L" --ttl 0h --as a --dir "$T"
expect  "a claim takes a ttl"            0 "claimed by a"      -- "$B" claim "$L" --ttl 1h --as a --dir "$T"
without "a fresh claim is not flagged"   "not renewed"         -- "$B" active --dir "$T"
expect  "the log has the ttl"            0 "claim_ttl: 1h"     -- "$B" log "$L" --dir "$T"
without "the item has no new field"      "ttl"                 -- cat "$T/items/T/$L.md"
age_the_log
expect  "an old claim is flagged"        0 "not renewed for"   -- "$B" active --dir "$T"
expect  "it stays claimed"               0 "claimed by a"      -- "$B" show "$L" --dir "$T"
expect  "the holder renews"              0 "$L renewed"        -- "$B" claim "$L" --as a --dir "$T"
without "a renewed claim is not flagged" "not renewed"         -- "$B" active --dir "$T"
expect  "the renewal is logged"          0 " a renew $L"       -- "$B" log "$L" --dir "$T"
expect  "another name cannot renew it"   1 "already claimed"   -- "$B" claim "$L" --as b --dir "$T"
expect "the plan is sound after the leases" 0 "0 errors" -- "$B" check "$T"
"$B" release "$L" --dir "$T" >/dev/null

# A pane renamed after it started keeps the old DOJO_PANE, so the bus is asked. A stand-in dojo is
# first on the PATH. Whatever it does, a write must go through.
D="$W/dojo-bin"; mkdir -p "$D"
standin() { printf '#!/bin/sh\n%s\n' "$1" > "$D/dojo"; chmod +x "$D/dojo"; }
A=$("$B" new --parent T1 --title Actor --dir "$T")
standin "printf '  other  claude local running\\n* renamed  claude local running\\n'"
expect  "a renamed pane logs its new name"  0 "$A edited"  -- env PATH="$D:$PATH" DOJO_PANE=old "$B" set "$A" title=one --dir "$T"
expect  "and the log has it"                0 " renamed edit" -- "$B" log "$A" --limit 1 --dir "$T"
expect  "a claim takes the new name"        0 "claimed by renamed" -- env PATH="$D:$PATH" DOJO_PANE=old "$B" claim "$A" --dir "$T"
expect  "and renews under it"               0 "$A renewed" -- env PATH="$D:$PATH" DOJO_PANE=old "$B" claim "$A" --dir "$T"
"$B" release "$A" --dir "$T" >/dev/null
expect  "--as still wins"                   0 "claimed by me" -- env PATH="$D:$PATH" DOJO_PANE=old "$B" claim "$A" --as me --dir "$T"
"$B" release "$A" --dir "$T" >/dev/null
expect  "BOCKA_ACTOR still wins"            0 "claimed by set" -- env PATH="$D:$PATH" DOJO_PANE=old BOCKA_ACTOR=set "$B" claim "$A" --dir "$T"
"$B" release "$A" --dir "$T" >/dev/null
standin "exit 3"
expect  "a failing dojo falls back"         0 "claimed by old" -- env PATH="$D:$PATH" DOJO_PANE=old "$B" claim "$A" --dir "$T"
"$B" release "$A" --dir "$T" >/dev/null
standin "printf '  nothing marked here\\n'"
expect  "no marked pane falls back"         0 "claimed by old" -- env PATH="$D:$PATH" DOJO_PANE=old "$B" claim "$A" --dir "$T"
"$B" release "$A" --dir "$T" >/dev/null
standin "sleep 30"
started=$(date +%s)
expect  "a hanging dojo falls back"         0 "claimed by old" -- env PATH="$D:$PATH" DOJO_PANE=old "$B" claim "$A" --dir "$T"
took=$(($(date +%s) - started))
if [ "$took" -gt 3 ]; then fails=$((fails + 1)); echo "FAIL a hanging dojo held the write for $took s"; fi
"$B" release "$A" --dir "$T" >/dev/null
rm -f "$D/dojo"
expect  "no dojo at all falls back"         0 "claimed by old" -- env PATH="$D:/usr/bin:/bin" DOJO_PANE=old "$B" claim "$A" --dir "$T"
"$B" release "$A" --dir "$T" >/dev/null

# A claim made in a Dojo pane logs the pane, as Dojo names it now; the item never carries it
standin "printf '* renamed  claude local running\\n'"
env PATH="$D:$PATH" DOJO_PANE=old "$B" claim "$A" --dir "$T" >/dev/null
expect  "a pane's claim logs its pane"      0 '"claim_pane"' -- "$B" log "$A" --limit 1 --json --dir "$T"
expect  "under its name now"                0 '"renamed"'    -- "$B" log "$A" --limit 1 --json --dir "$T"
without "and the item does not carry it"    "claim_pane"     -- "$B" show "$A" --dir "$T"
"$B" release "$A" --dir "$T" >/dev/null
"$B" claim "$A" --as me --dir "$T" >/dev/null
without "a claim outside Dojo logs no pane" "claim_pane"     -- "$B" log "$A" --limit 1 --json --dir "$T"
"$B" release "$A" --dir "$T" >/dev/null
rm -f "$D/dojo"

# A claim, a release, a close or a brief in a Dojo pane sets the pane's label to what it holds,
# through dojo label; outside a pane, nothing is called
L1=$("$B" new --parent T1 --title "Label one" --dir "$T"); L2=$("$B" new --parent T1 --title "Label two" --dir "$T")
printf '#!/bin/sh\ncase "$1" in\n  panes) printf "* worker  claude local running\\n" ;;\n  label) shift; printf "label:%%s\\n" "$*" >> "%s/labels" ;;\nesac\n' "$W" > "$D/dojo"
chmod +x "$D/dojo"
inpane() { env PATH="$D:$PATH" DOJO_PANE=worker DOJO_TOKEN=t "$B" "$@" --dir "$T" >/dev/null; }
lastlabel() { tail -1 "$W/labels" 2>/dev/null; }
inpane claim "$L1" --as worker
expect  "a claim labels its pane"           0 "label:$L1"        -- lastlabel
inpane claim "$L2" --as worker
expect  "with all it holds there"           0 "label:$L1, $L2"   -- lastlabel
# A coordinator claiming for another worker from its own pane: that work is not done here
L3=$("$B" new --parent T1 --title "Label three" --dir "$T")
inpane claim "$L3" --as helper
expect  "a claim for another name leaves the label" 0 "label:$L1, $L2" -- lastlabel
without "and logs no pane for it"           "claim_pane"         -- "$B" log "$L3" --limit 1 --json --dir "$T"
"$B" release "$L3" --dir "$T" >/dev/null
inpane release "$L1"
expect  "a release takes it off"            0 "label:$L2"        -- lastlabel
inpane set "$L2" status=done evidence=none note="checks"
expect  "a close clears it"                 0 "label:"           -- lastlabel
without "nothing is left on it"             "$L2"                -- lastlabel
inpane claim "$L1" --as worker
: > "$W/labels"
inpane prime --as worker
expect  "a brief puts it back after a restart" 0 "label:$L1"     -- lastlabel
: > "$W/labels"
env PATH="$D:$PATH" DOJO_PANE=worker "$B" release "$L1" --dir "$T" >/dev/null
without "outside a pane nothing is called"  "label"              -- cat "$W/labels"
rm -f "$D/dojo"

# What others changed since an agent last looked, once each
expect  "changes asks whose look"           1 "whose last look"   -- "$B" changes --dir "$T"
expect  "a first look lists the last day"   0 "$A released (was"  -- "$B" changes --as watcher --dir "$T"
expect  "a second look lists nothing"       0 "nothing changed by others" -- "$B" changes --as watcher --dir "$T"
"$B" set "$A" hold="wait for it" --as owner --dir "$T" >/dev/null
expect  "the owner's change is starred"     0 "owner $A held: wait for it" -- "$B" changes --as watcher --dir "$T"
expect  "and listed once"                   0 "nothing changed by others" -- "$B" changes --as watcher --dir "$T"
"$B" set "$A" hold= --as owner --dir "$T" >/dev/null
expect  "--since lists from a time"         0 "$A hold removed"   -- "$B" changes --as watcher --since 1h --dir "$T"
expect  "and leaves the cursor"             0 "* "                -- "$B" changes --as watcher --dir "$T"
expect  "--since needs no name"             0 "$A hold removed"   -- "$B" changes --since 1h --dir "$T"
expect  "--since refuses a bad time"        1 "bad --since"       -- "$B" changes --as watcher --since soon --dir "$T"
expect  "changes as json"                   0 '"command":"changes"' -- "$B" changes --json --as watcher --since 1h --dir "$T"
expect  "the text keeps to its limit"       0 "more: bocka changes --as watcher --since" -- "$B" changes --as watcher --since 1h --limit 1 --dir "$T"
expect  "changes refuses a bad limit"       1 "bad limit"         -- "$B" changes --as watcher --since 1h --limit 0 --dir "$T"
without "the asker's own changes are left out" "$A hold removed" -- "$B" changes --as owner --since 1h --dir "$T"
"$B" set "$A" hold="again" --as owner --dir "$T" >/dev/null
expect  "the brief opens with it"           0 "Since you last looked (1, the owner's first, starred):" -- "$B" prime --as watcher --dir "$T"
expect  "and moves the same cursor"         0 "nothing changed by others" -- "$B" changes --as watcher --dir "$T"
without "a brief with nothing new says nothing" "Since you last looked" -- "$B" prime --as watcher --dir "$T"
expect  "the brief as json has them"        0 '"changes":['        -- "$B" prime --json --as watcher --dir "$T"
"$B" set "$A" hold= --as owner --dir "$T" >/dev/null

# The pane told of the owner's changes when no claim holder can be named, kept on this machine
expect  "no coordinator yet"                0 "no coordinator for this plan" -- "$B" coordinator --dir "$T"
expect  "a coordinator is set"              0 "coordinator: fable" -- "$B" coordinator fable --dir "$T"
expect  "and read back"                     0 "coordinator: fable" -- "$B" coordinator --dir "$T"
expect  "and cleared"                       0 "no coordinator for this plan" -- "$B" coordinator --clear --dir "$T"
expect  "only for a plan folder"            1 "is not a plan folder" -- "$B" coordinator fable --dir "$W"
without "the plan is not written"           "coordinator"      -- cat "$T/bocka-store"

# Dojo's relay: the same binary under the name bocka-relay, with the words of a remote pane.
ln -s "$(cd "$(dirname "$B")" && pwd)/$(basename "$B")" "$W/bocka-relay"
Y="$W/bocka-relay"
other="$W/other"
"$B" init "$other" --name Other >/dev/null
relay() { env BOCKA_STORE="$T" RELAY_PANE=remote "$Y" "$@"; }
expect "the relay lists changes for its pane" 0 "$A hold removed" -- relay changes
expect "once"                                0 "nothing changed by others" -- relay changes
expect "and takes nothing with it"           2 "changes takes nothing here" -- relay changes --since 1h
item() { "$B" new --parent T1.1 --title "$1" --dir "$T"; }
R=$(item Relayed)
Q=$(item Decision)
"$B" set "$Q" owner_decision="Which?" owner_options="A | B" --dir "$T" >/dev/null
J=$(item Action)
"$B" set "$J" owner_action="Sign it" --dir "$T" >/dev/null
H=$(item Held)
"$B" set "$H" hold="Wait" --dir "$T" >/dev/null
C=$(item Theirs)
"$B" claim "$C" --as other --dir "$T" >/dev/null
Z=$(item Closed)
"$B" set "$Z" status=declined note="Owner said no" --dir "$T" >/dev/null
tree() { find "$T" "$other" -type f ! -name '.DS_Store' -exec shasum {} + | sort; }

before=$(tree)
expect "relay needs a pane"          2 "no RELAY_PANE"      -- env BOCKA_STORE="$T" "$Y" claim "$R"
expect "relay refuses the owner"     2 "the owner's"        -- env BOCKA_STORE="$T" RELAY_PANE=owner "$Y" claim "$R"
expect "relay refuses Owner too"     2 "the owner's"        -- env BOCKA_STORE="$T" RELAY_PANE=" Owner" "$Y" claim "$R"
expect "relay no words"              2 "the relay takes"    -- relay
for verb in init use where rename import check list search waiting export notes note log new project move link unlink help --help; do
  expect "relay refuses $verb"       2 "the relay takes"    -- relay "$verb" "$R"
done
expect "leading --dir"               2 "the relay takes"    -- relay --dir "$other" claim "$R"
expect "leading --store"             2 "the relay takes"    -- relay --store "$other" claim "$R"
expect "leading --as"                2 "the relay takes"    -- relay --as owner claim "$R"
expect "trailing --dir"              2 "one item ID"        -- relay claim "$R" --dir "$other"
expect "trailing --as"               2 "one item ID"        -- relay claim "$R" --as owner
expect "trailing --store"            2 "one item ID"        -- relay release "$R" --store "$other"
expect "--ttl is a flag too"         2 "one item ID"        -- relay claim "$R" --ttl 900d
expect "flag as ID"                  2 "not an item ID"     -- relay show --dir
expect "flag as set ID"              2 "not an item ID"     -- relay set --as owner status=done
expect "set with --as"               2 "not key=value"      -- relay set "$R" --as owner status=done
expect "set with --dir"              2 "not key=value"      -- relay set "$R" status=done --dir "$other"
expect "ready with a flag"           2 "takes nothing"      -- relay ready --dir "$other"
expect "active with a flag"          2 "takes nothing"      -- relay active --project T
for key in owner_decision owner_options owner_action owner_problem hold replace_body body reviewed title size markers runs_on repos; do
  expect "relay refuses $key"        2 "cannot set $key"    -- relay set "$R" "$key=x"
done
expect "owner key beside a status"   2 "cannot set owner_decision" -- relay set "$Q" status=partial note=x owner_decision=
expect "newline in a note"           2 "one line"           -- relay set "$R" status=partial "note=a
owner_action: signed"
expect "newline in body+"            2 "one line"           -- relay set "$R" "body+=a
---"
expect "return in body+"             2 "one line"           -- relay set "$R" "$(printf 'body+=a\rb')"
expect "newline in an ID"            2 "one line"           -- relay claim "$R
"
expect "newline in a pane"           2 "one line"           -- env BOCKA_STORE="$T" RELAY_PANE="a
b" "$Y" claim "$R"
expect "field given twice"           2 "given twice"        -- relay set "$R" status=partial status=done note=x
expect "note with no status"         2 "goes with a status" -- relay set "$R" note=x
expect "body+ beside a status"       2 "on its own"         -- relay set "$R" status=done body+=x
expect "close a decision"            1 "waits on the owner" -- relay set "$Q" status=done
expect "decline a decision"          1 "waits on the owner" -- relay set "$Q" status=declined note=no
expect "close an action"             1 "waits on the owner" -- relay set "$J" status=done
expect "kill an action"              1 "waits on the owner" -- relay set "$J" status=killed note=no
expect "close a held item"           1 "waits on the owner" -- relay set "$H" status=deferred note=later
expect "reopen a closed item"        1 "does not reopen"    -- relay set "$Z" status=open
expect "close a closed item"         1 "does not reopen"    -- relay set "$Z" status=done
expect "release another's claim"     1 "claimed by other"   -- relay release "$C"
expect "close another's claim"       1 "claimed by other"   -- relay set "$C" status=done
expect "claim another's claim"       1 "already claimed"    -- relay claim "$C"
expect "claim what waits"            1 "cannot be claimed"  -- relay claim "$Q"
after=$(tree)
if [ "$before" != "$after" ]; then fails=$((fails + 1)); echo "FAIL a refused relay changed a file"; fi

expect "relay claims"                0 "claimed by remote"  -- relay claim "$R"
expect "relay adds"                  0 "$R"                 -- relay set "$R" "body+=--dir $other"
expect "relay sets a status"         0 "partial"            -- relay set "$R" status=partial "note=--as owner"
expect "the flag stayed text"        0 "Relayed from remote: --dir $other" -- "$B" show "$R" --dir "$T"
expect "the note stayed text"        0 "Relayed from remote: --as owner"   -- relay show "$R"
expect "relay reads ready"           0 "reviewed"           -- relay ready
expect "relay reads active"          0 "$R"                 -- relay active
expect "relay keeps a decision open" 0 "partial"            -- relay set "$Q" status=partial note=looking
expect "relay releases"              0 "released"           -- relay release "$R"
expect "BOCKA_ACTOR is not the name" 0 "claimed by remote"  -- env BOCKA_ACTOR=boss BOCKA_STORE="$T" RELAY_PANE=remote "$Y" claim "$R"
relay release "$R" >/dev/null
expect "relay closes its own"        0 "done"               -- relay set "$R" status=done evidence=pr:1
log=$("$B" log "$R" --dir "$T")
for op in claim edit set_status release; do
  printf '%s\n' "$log" | grep -q "remote $op" || { fails=$((fails + 1)); echo "FAIL the log does not name remote for $op:"; printf '%s\n' "$log" | head -8; }
done
actors=$(printf '%s\n' "$log" | awk '/^[0-9]{4}-/ { print $3 }' | sort -u | tr '\n' ' ')
if [ "$actors" != "cli remote " ]; then fails=$((fails + 1)); echo "FAIL the log's actors are: $actors"; fi

# Selection and claim are one local write-locked operation.
P="$W/pick"
"$B" init "$P" >/dev/null
"$B" project new C "Pick" --dir "$P" >/dev/null
"$B" new --parent C --title First --dir "$P" >/dev/null
"$B" new --parent C --title Second --dir "$P" >/dev/null
"$B" ready --claim --as worker-a --project C --dir "$P" > "$W/pick-a" 2>&1 & pa=$!
"$B" ready --claim --as worker-b --project C --dir "$P" > "$W/pick-b" 2>&1 & pb=$!
wait "$pa"; a=$?
wait "$pb"; b=$?
if [ "$a" != 0 ] || [ "$b" != 0 ] || [ "$(awk 'NR==1 {print $1}' "$W/pick-a")" = "$(awk 'NR==1 {print $1}' "$W/pick-b")" ]; then
  fails=$((fails + 1)); echo "FAIL simultaneous ready --claim must pick distinct items"
fi
expect "both claims persist, first actor" 0 "worker-a" -- "$B" active --dir "$P"
expect "both claims persist, second actor" 0 "worker-b" -- "$B" active --dir "$P"
expect "an empty claim queue is successful" 0 "nothing ready to claim" -- "$B" ready --claim --as worker-c --dir "$P"
expect "claim-only options need the mode" 1 "need --claim" -- "$B" ready --ttl 1h --dir "$P"

# Counts include transitive dependents once, and exclude closed work.
U="$W/unblocks"
"$B" init "$U" >/dev/null
"$B" project new U "Count" --dir "$U" >/dev/null
for title in First Second Third Closed; do "$B" new --parent U --title "$title" --dir "$U" >/dev/null; done
"$B" link U2 blocked_by U1 --dir "$U" >/dev/null
"$B" link U3 blocked_by U2 --dir "$U" >/dev/null
"$B" link U3 blocked_by U1 --dir "$U" >/dev/null
"$B" link U4 blocked_by U1 --dir "$U" >/dev/null
"$B" set U4 status=done evidence=pr:1 --dir "$U" >/dev/null
queue_count() {
  name=$1; id=$2; count=$3; shift 3
  out=$("$@")
  if ! printf '%s\n' "$out" | awk -F '\t' -v id="$id" -v n="$count" '$1 == id && $NF == "unblocks " n { found=1 } END { exit !found }'; then
    fails=$((fails + 1)); echo "FAIL $name: wrong or missing unblock count"
  fi
}
queue_count "ready transitive count" U1 2 "$B" ready --dir "$U"
"$B" set U1 owner_action="Check this" --dir "$U" >/dev/null
queue_count "waiting owner count" U1 2 "$B" waiting --dir "$U"
queue_count "waiting blocked count" U2 1 "$B" waiting --dir "$U"
queue_count "waiting zero count" U3 0 "$B" waiting --dir "$U"

# A retired ID comes back under itself, and only a retired one
printf 'T99: old-plan.md\n' > "$T/retired-ids.txt"
expect "revive refuses a fresh ID" 1 "was never retired"    -- "$B" revive T98 --parent T --title Back --dir "$T"
expect "revive brings it back"   0 "T99"                     -- "$B" revive T99 --parent T --title Back --body "From the archive." --dir "$T"
expect "the revived item shows"  0 "From the archive."      -- "$B" show T99 --dir "$T"
without "the list let go of it"  "T99"                       -- cat "$T/retired-ids.txt"
# An agent's done carries evidence; the refusal says what to add; the owner's word needs none
"$B" new --parent T --title "Proof one" --dir "$T" >/dev/null
"$B" new --parent T --title "Proof two" --dir "$T" >/dev/null
P1=$("$B" search "Proof one" --dir "$T" | head -1 | cut -f1)
P2=$("$B" search "Proof two" --dir "$T" | head -1 | cut -f1)
expect "done without evidence"    1 "needs evidence: add evidence=pr:<n>" -- "$B" set "$P1" status=done --as worker --dir "$T"
expect "a bad evidence word"      1 "bad evidence"           -- "$B" set "$P1" status=done evidence=pr:abc --as worker --dir "$T"
expect "none needs a why"         1 "why there is no proof"  -- "$B" set "$P1" status=done evidence=none --as worker --dir "$T"
expect "done with evidence"       0 "done"                   -- "$B" set "$P1" status=done evidence=pr:633,commit:b3e87703 --as worker --dir "$T"
expect "the evidence is shown"    0 "evidence: [pr:633, commit:b3e87703]" -- "$B" show "$P1" --dir "$T"
expect "the owner's done"         0 "done"                   -- "$B" set "$P2" status=done --as owner --dir "$T"
expect "proof added later"        0 "edited"                 -- "$B" set "$P2" evidence=file:docs/x.md --as worker --dir "$T"
expect "the marker moved to 6"    0 "format: 6"              -- cat "$T/bocka-store"

# A dated hold comes back on its date; a verification expires; neither is released by itself
"$B" new --parent T --title "Wake one" --dir "$T" >/dev/null
"$B" new --parent T --title "Wake two" --dir "$T" >/dev/null
W1=$("$B" search "Wake one" --dir "$T" | head -1 | cut -f1)
W2=$("$B" search "Wake two" --dir "$T" | head -1 | cut -f1)
expect "hold_until needs a hold"  1 "hold_until needs a hold" -- "$B" set "$W1" hold_until=2020-01-01 --dir "$T"
expect "hold_until is a date"     1 "must be a date"          -- "$B" set "$W1" hold=why hold_until=soon --dir "$T"
expect "a dated hold"             0 "on hold"                 -- "$B" set "$W1" hold=hypotheses hold_until=2020-01-01 --dir "$T"
expect "verified in the past"     0 "edited"                  -- "$B" set "$W2" verified=2020-01-01 verify_every=2w --dir "$T"
expect "verified is never ahead"  1 "not a future one"        -- "$B" set "$W2" verified=2999-01-01 --dir "$T"
expect "due lists the wake"       0 "came back 2020-01-01"    -- "$B" due --dir "$T"
expect "due lists the expiry"     0 "verification expired 2020-01-15" -- "$B" due --dir "$T"
expect "the hold is not released" 0 "wake date 2020-01-01 passed" -- "$B" waiting --dir "$T"
expect "due as json"              0 '"command":"due"'         -- "$B" due --json --dir "$T"
expect "prime counts what is due" 0 "Due: 2 (bocka due)"      -- "$B" prime --as worker --dir "$T"
expect "the marker moved to 7"    0 "format: 7"               -- cat "$T/bocka-store"

# Pictures. A one-pixel PNG, made by hand so the check needs no image tool.
printf '\211PNG\r\n\032\n\000\000\000\rIHDR\000\000\000\001\000\000\000\001\010\006\000\000\000\037\025\304\211\000\000\000\rIDATx\234c\370\017\000\001\001\001\000\030\335\215\260\000\000\000\000IEND\256B`\202' > "$W/dot.png"
printf 'not a picture\n' > "$W/note.txt"
P=$("$B" new --parent T1 --title "Pictures" --dir "$T" | tail -1)
expect "attach needs a caption"    2 "needs a caption"         -- "$B" attach "$P" "$W/dot.png" --dir "$T"
expect "attach refuses a non-picture" 1 "not a picture Bocka takes" -- "$B" attach "$P" "$W/note.txt" --caption "a note" --dir "$T"
expect "attach refuses ] in a caption" 1 "cannot hold ]"       -- "$B" attach "$P" "$W/dot.png" --caption "a ] b" --dir "$T"
dd if=/dev/zero bs=1048576 count=11 2>/dev/null > "$W/big.png"
expect "attach refuses over 10 MB" 1 "the most is 10 MB"       -- "$B" attach "$P" "$W/big.png" --caption "big" --dir "$T"
expect "attach copies the picture" 0 "picture attached"        -- "$B" attach "$P" "$W/dot.png" --caption "One dot" --dir "$T"
F=$(ls "$T/items/T/$P/" | head -1)
expect "the file is named by date, number and caption" 0 "-1-one-dot.png" -- ls "$T/items/T/$P/"
expect "the source stays"          0 "dot.png"                 -- ls "$W"
expect "show names the picture"    0 "(picture: items/T/$P/$F, \"One dot\")" -- "$B" show "$P" --dir "$T"
expect "show as json"              0 '"caption":"One dot"'     -- "$B" show "$P" --json --dir "$T"
expect "the log keeps the sha256"  0 "image_sha256"            -- "$B" log "$P" --json --dir "$T"
without "the log keeps no bytes"   "IHDR"                      -- cat "$T"/log/*.jsonl
expect "a clean plan checks clean" 0 "0 warnings"              -- "$B" check "$T"
# a body line whose file is missing, and a file no line names: both warnings, never errors
mv "$T/items/T/$P/$F" "$W/moved.png"
expect "check reports a missing picture" 0 "is named in the text and missing" -- "$B" check "$T"
mv "$W/moved.png" "$T/items/T/$P/$F"
cp "$W/dot.png" "$T/items/T/$P/$F (conflict).png"
expect "check reports a file no line names" 0 "no line of $P names it" -- "$B" check "$T"
rm "$T/items/T/$P/$F (conflict).png"
expect "detach moves it aside"     0 "picture removed"         -- "$B" detach "$P" "$F" --dir "$T"
expect "the removed folder keeps it" 0 "$F"                    -- ls "$T/items/T/$P/removed/"
without "the line is gone"         "One dot"                   -- "$B" show "$P" --dir "$T"
expect "detach of an unknown file" 1 "has no picture"          -- "$B" detach "$P" nope.png --dir "$T"
expect "a second picture takes the next number" 0 "-2-one-dot.png" -- "$B" attach "$P" "$W/dot.png" --caption "One dot" --dir "$T"

# The owner's priority queue. A plan of its own, so the checks above do not move.
Q="$W/queue"
"$B" init "$Q" --name Queue >/dev/null && "$B" project new Q "Queue" --dir "$Q" >/dev/null
for t in One Two Three Four; do "$B" new --parent Q --title "$t" --dir "$Q" >/dev/null; done
expect "an empty queue says how to fill it" 0 "bocka prio <ID>"        -- "$B" prio --dir "$Q"
without "no queue, no prime section"   "Priority queue"                -- "$B" prime --as worker --dir "$Q"
expect "a mark goes to the end"        0 "Q3 priority 1"               -- "$B" prio Q3 --dir "$Q"
expect "the first mark is format 8"    0 "format: 8"                   -- cat "$Q/bocka-store"
expect "first puts it in front"        0 "Q2 priority 1"               -- "$B" prio Q2 --first --dir "$Q"
expect "after places it"               0 "Q4 priority 2"               -- "$B" prio Q4 --after Q2 --dir "$Q"
expect "a mark again keeps its place"  0 "no change"                   -- "$B" prio Q4 --dir "$Q"
expect "a place outside the queue"     1 "Q1 is not in the priority queue" -- "$B" prio Q4 --before Q1 --dir "$Q"
expect "two places at once"            2 "usage:"                      -- "$B" prio Q4 --first --off --dir "$Q"
expect "an unknown item"               1 "no item Q9"                  -- "$B" prio Q9 --dir "$Q"
"$B" claim Q4 --as worker --dir "$Q" >/dev/null
expect "the queue lists each state"    0 "2	Q4	-	Four	in progress" -- "$B" prio --dir "$Q"
expect "the queue in order"            0 "1	Q2	-	Two	ready"      -- "$B" prio --dir "$Q"
"$B" set Q1 hold="waits on a box" --dir "$Q" >/dev/null && "$B" prio Q1 --dir "$Q" >/dev/null
expect "a held item says it once"      0 "Q1	-	One	held: waits on a box" -- "$B" prio --dir "$Q"
without "not twice"                    "held: held"                    -- "$B" prio --dir "$Q"
"$B" prio Q1 --off --dir "$Q" >/dev/null && "$B" set Q1 hold= --dir "$Q" >/dev/null
expect "ready lists the queue first"   0 "priority (2)"                -- "$B" ready --dir "$Q"
expect "ready marks a queued item"     0 "priority 3"                  -- "$B" ready --dir "$Q"
without "ready lists it once"          "reviewed (3)"                  -- "$B" ready --dir "$Q"
expect "an unmarked item is claimable" 0 "Q1 claim"                  -- "$B" claim Q1 --as third --dir "$Q"
"$B" release Q1 --dir "$Q" >/dev/null
expect "prime shows the queue first"   0 "Priority queue (3):"         -- "$B" prime --as worker --dir "$Q"
expect "prime's rule on the queue"     0 "first ready item of the priority queue" -- "$B" prime --as worker --dir "$Q"
expect "json carries the place"        0 '"queue_position":1'          -- "$B" show Q2 --json --dir "$Q"
expect "prio as json"                  0 '"command":"prio"'            -- "$B" prio --json --dir "$Q"
expect "a mark prints no json"         2 "refused: --json lists the queue" -- "$B" prio Q1 --json --dir "$Q"
expect "ready --claim takes the queue's first" 0 "Q2 claim"            -- "$B" ready --claim --as other --dir "$Q"
expect "off takes it out"              0 "Q3 priority off"             -- "$B" prio Q3 --off --dir "$Q"
expect "closing takes it out"          0 "Q2 status declined"          -- "$B" set Q2 status=declined note=gone --dir "$Q"
expect "a closed item is refused"      1 "a closed item has no place"  -- "$B" prio Q2 --dir "$Q"
expect "the queue after"               0 "priority queue (1)"          -- "$B" prio --dir "$Q"
expect "each mark is in the log"       0 "put in the priority queue"   -- "$B" changes --as reader --dir "$Q"

# A read keeps an index for the next, in Bocka's cache folder and readable by this user alone, never in
# the plan; an item changed behind it is read again, and an index that is damaged is not used.
export BOCKA_CACHE_DIR="$cache/one-plan"
expect "a read before the index"       0 "Cat"                         -- "$B" show T1.1 --dir "$T"
set -- "$BOCKA_CACHE_DIR"/reads/*.index
index=$1
[ -n "$index" ] && [ "$(stat -c %a "$index" 2>/dev/null || stat -f %Lp "$index")" = 600 ] || { fails=$((fails + 1)); echo "FAIL the read index is not in the cache folder, private"; }
[ -z "$(find "$T" -name '*.index')" ] || { fails=$((fails + 1)); echo "FAIL a read index is in the plan folder"; }
sed 's/^title: Cat$/title: Dog/' "$T/items/T/T1.1.md" > "$W/edited" && cat "$W/edited" > "$T/items/T/T1.1.md"
expect "a file changed behind the index is read again" 0 "Dog"         -- "$B" show T1.1 --dir "$T"
[ -n "$index" ] && printf 'bocka-read-index 1\n/garbage' > "$index"
expect "a damaged index is not used"   0 "Dog"                         -- "$B" show T1.1 --dir "$T"

if [ "$fails" = 0 ]; then echo "cli checks: all pass"; else echo "cli checks: $fails failed"; exit 1; fi
