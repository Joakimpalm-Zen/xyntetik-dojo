# The Bocka store format

A store is a plain folder the owner chooses, often inside a synced directory, which is its backup.
Bocka does no git. The app and the `bocka` CLI are views over the folder.

    bocka-store                the marker: format version and name
    items/<PROJECT>/<ID>.md    one file per item, under the item's home project
    items/<PROJECT>/<ID>/      the item's pictures; removed/ inside it holds the ones taken out
    notes/<nn>-<slug>.md       text that belongs to no item, numbered in source order
    notes/retired/             notes taken out of use, kept as they were; nothing reads them
    log/<YYYY-MM>.jsonl        the change log, one line per operation
    retired-ids.txt            IDs the archive names and the plan no longer defines
    READONLY                   marker: every write is refused
    TRIAL                      marker: the app shows the trial banner
    import-report.md           written by `bocka import`, not part of the data

`bocka import` writes `READONLY` by default, because an import is a record of the plan; with
`--writable`, and from the app, it makes an ordinary store in an empty folder. `make trial` copies an
import, removes `READONLY` and adds `TRIAL`. `TRIAL` changes nothing but the banner. A store with
neither marker is an ordinary writable store.

## The marker

`bocka-store` holds `key: value` lines, as the front matter does, with no `---` lines and no body:

    format: 1
    name: Xyntetik Bocka

The name is what the app shows for the plan; `bocka rename "<name>"` changes it and keeps the
format. A store with a format newer than this build knows is refused with a plain message, so a later change
can migrate or refuse. A folder with `items/` and no marker, from before markers, still opens under
the folder's own name.

A new store is format 1, and a store moves up only when it first uses what a later format added, so
it stays open to older builds until then. Reading an older format needs no migration.

Format 2 added claims: `claimed_by` and `claimed`. The first claim rewrites the marker to `format: 2`
and then writes the item. Undoing a claim does not lower the marker.

Format 3 added `owner_options` as plain answers. Format 4 is the picklist: an answer may carry a why,
and `owner_discuss` says the owner wants to talk. The first question, answer list or discussion written
makes the marker `format: 4`. A format 3 folder reads as it is. A build that knows only format 3 refuses
a format 4 folder with a plain message and writes nothing, so it never shows a why as part of an answer.

Format 5 added `owner_problem`: the owner tried an owner action and it did not work. The first problem
reported makes the marker `format: 5`. A format 4 folder reads as it is, and a build that knows only
format 4 refuses a format 5 folder with a plain message.

Format 7 added `hold_until`, `verified` and `verify_every` (wake dates and re-verification). The first of
them written makes the marker `format: 7`; a build that knows only format 6 refuses a format 7 folder.

Format 6 added `evidence`, typed proof on a done item. The first evidence written makes the marker
`format: 6`. A format 5 folder reads as it is, and a build that knows only format 5 refuses a format 6
folder with a plain message.

Format 8 added `priority`, the owner's priority queue. The first item put in the queue makes the
marker `format: 8`. Until then a format 7 folder reads and writes as it did, and nothing on disk
changes. A build that knows only format 7 refuses a format 8 folder with a plain message and writes
nothing. Rule: install the new build everywhere before the first `bocka prio`.

## Finding the store

`--store` or `--dir`, then `BOCKA_STORE`, then `~/.config/bocka/store`, which holds the absolute path
in one line. The app writes that file when a folder is chosen, and `bocka use <dir>` writes it for
the CLI. `recent` beside it lists the last folders, latest first. `BOCKA_CONFIG_DIR` moves both.

The app keeps when you last looked at each plan in `~/.config/bocka/last-look`, one line per plan. It
stays per machine and writes nothing to the plan folder.

## File grammar

A file is UTF-8 with LF line ends in the front matter:

    file     = "---\n" { field "\n" } "---\n" body
    field    = key ": " value
    key      = 1 or more of a-z, 0-9, _
    value    = scalar | list
    scalar   = any text on one line, not empty, no outer spaces
    list     = "[" [ word { ", " word } ] "]"
    word     = text with no space, comma or bracket
    body     = every byte after the closing line, up to the end of the file

There are no quotes, no escapes, no comments and no nesting. Each key appears at most once. The
schema decides what a value is: only the keys listed as lists below are parsed as lists, so a title
such as `[lab 2026-09-28] A title: with a colon` is a scalar and needs no quoting. The body is
carried byte for byte. It may hold `---` lines, because only the first closing line ends the front
matter. An unknown key is an error, so a typing slip cannot pass as data.

## Item fields

Written in this order; optional fields are left out when they have no value.

| Field | Required | Meaning |
|---|---|---|
| `id` | yes | Equals the file name. Never changes. |
| `title` | yes | Derived for reading the outline; the verbatim text is the body. |
| `kind` | yes | `project`, `segment`, `category` or `assignment`. Anything deeper is still `assignment`. |
| `project` | yes | The home project letter. Equals the folder. |
| `parent` | not on a project | The parent ID. A move changes this field and nothing else. |
| `rank` | yes | Integer sibling order. The importer assigns 10, 20, 30. |
| `priority` | no | The item's place in the owner's priority queue, an integer, lowest first. Written only while the item is queued. Places are 10, 20, 30, and an item put between two takes the midpoint, so a move rewrites one item; the queue is renumbered 10, 20, 30 only when there is no gap. Closing an item takes it out, and reopening it does not put it back. A project is never queued. |
| `status` | yes | `open`, `partial`, `done`, `declined`, `deferred` or `killed`. |
| `status_note` | see below | The open remainder, or the reason or reopen trigger. One line. |
| `closed` | no | The date an item became done, declined, deferred or killed, `YYYY-MM-DD`. Moving between those keeps the first date; reopening to open or partial clears it. Items closed before this rule may have none. |
| `size` | no | As written: S, M, L, XL, or a range such as M-L or S/M. |
| `markers` | no | List of raw plan markers: `owner`, `blocked`, `hold`. Weak versions of the fields below. They count until an edit clears them, reviewed or not. |
| `mentions` | no | List of other IDs the text names, untyped, not all of them real. Set at import; an edit does not recompute it. |
| `blocked_by` | no | List of IDs that must close first. `blocks` is never stored: it is the reverse lookup. |
| `same_as` | no | List of IDs that are this same work. The importer sets it only from a text of exactly `= <ID>`. |
| `related` | no | List of IDs worth reading alongside. |
| `runs_on` | no | List of where the work runs. |
| `repos` | no | List of repositories it touches. |
| `evidence` | no | List of what proves a done item done, each word `kind:value`: `pr:633` or `pr:<repo>#633`, `commit:b3e87703` or `commit:<repo>@<sha>` (7 to 40 hex), `test:<target or file>`, `file:<path>`; or the single word `none`, with a status note saying why there is no proof. Only a done item has it, and reopening clears it. A done written from the command line by any name but `owner` (the app's) is refused without it: `refused: R1.2 done needs evidence: add evidence=pr:<n> (or commit:<sha>, test:<target>, file:<path>), or evidence=none with note="why"`. Declined, deferred and killed take no evidence; their note is the record. Items closed before format 6 are not backfilled. |
| `hold` | no | Why this item and everything under it waits. One line. An empty reason is refused. |
| `hold_until` | no | The date (YYYY-MM-DD) the hold comes back on. It needs a `hold`, and releasing the hold clears it. From that date `bocka due` lists the item and its waiting reason adds "wake date ... passed"; the item stays held until someone releases it. |
| `owner_decision` | no | A question only the owner can answer. One line. Covers the subtree as a hold does. |
| `owner_options` | no | The picklist for `owner_decision`: two to four answers in one line, separated by ` \| `, the recommended one first. An answer may add why after ` :: `, as in `Keep it :: it costs nothing \| Drop it`. Neither part holds `\|` or `::`. |
| `owner_discuss` | no | The owner wants to talk it through: the date, then `: ` and a comment if there is one. The question stays open. New answers, a new question or an answer clear it. |
| `owner_action` | no | Something only the owner can do. One line. Covers the subtree as a hold does. |
| `owner_problem` | no | The owner tried the action and it did not work: the date, then `: ` and what went wrong. The action is cleared and the item is back with the agents. A new owner action, closing the item or `bocka set <ID> owner_problem=` clears it. |
| `claimed_by` | no | Who has this item. Set and cleared together with `claimed`, through `bocka claim` and `bocka release`. |
| `claimed` | no | The date of the claim, `YYYY-MM-DD`. |
| `reviewed` | no | `false` on everything imported, `true` on anything created. Absent means `false`; every writer writes it. |
| `verified` | no | The date (YYYY-MM-DD) someone last checked the item's premise against reality; `verified=today` writes today's. Never in the future. Separate from `reviewed`, which says only that the wording was read. |
| `verify_every` | no | How long a verification holds: `30d`, `8w` or `3m` (a month is 30 days); 30 days when absent. Once `verified` plus this has passed, `bocka due` lists the open item as an expired verification. An item never verified never expires. |
| `defined_in` | no | The item (or note) whose span holds this item's text. The body is then empty. Giving the item a body clears this. |
| `conflicts_with` | no | The item holding the plan ID this item also claims. |
| `source_commit` | no | Commit of the source file. |
| `source_sha256` | no | sha256 of the whole source file. |
| `source_lines` | no | Inclusive 1-based span such as `2176-2190`. |

IDs never change, and order is `rank`. The ID prefix is history, which is why `project` and `parent`
are fields and are never derived from the ID or the path after import.

An item normally has a plan ID. When a plan defines an ID twice, the first definition keeps it and
the later one gets the provisional key `<ID>~L<line>`, such as `R9.1~L120`. The tilde cannot occur
in a plan ID. `conflicts_with` names the holder and `bocka check` lists the pair as a warning until
a human gives the item a real ID in the source plan.

The source is three flat keys because the grammar has no nesting and a positional list would be
harder to read.

`status_note` is required on `partial`, `declined`, `deferred` and `killed`. `bocka check` treats a
missing one as a warning on imported items and an error on anything else; the same goes for a kind
under the wrong kind. An imported item is one with `source_lines`.

Allowed parents: a segment under a project, a category under a segment, an assignment under a
category or an assignment.

## Projects

The projects are the items of kind `project`, in rank order, with the title as the name. A project ID
is 1 to 3 capital letters, unique, and never letters that any ID in the store, in a mention or in the
retired list starts with.

An import takes its projects from the plan. A plan lists them under a heading named `Projects`, one
list line each, the letters, a colon and the title:

    ## Projects

    - W: Website
    - APP: Phone app

The projects are made in that order, and only words that start with those letters are read as IDs. A
segment heading under other letters (`## Z9 - Title`) is kept as a note and listed in the report. A plan
with no such list has the projects its segment headings name (`## W1 - Title` makes W), each titled
with its letters, in the order they come. An archive is then read for the IDs of those projects only,
so a plan whose archive names a project it has no heading for should list its projects. `sample/plan.md`
shows the form.

## IDs are never reused

A new ID is the parent ID plus the highest used number plus one, never a gap, because a gap may be a
number whose history was lost. Used means every ID in the store, in any `mentions` or link, and in
`retired-ids.txt`. A deeper ID counts for its prefix, so R5.9.1 uses R5.9. A new segment is the project
letter plus the next number. A provisional `~L` key takes no children until it has a real ID.

## retired-ids.txt

One line per ID, sorted: `<ID>: <file>, <file>`, naming the archive files. An ID is retired when the
archive names it and the plan does not define it. A range written `S12.1-.5` counts for every number
in it. Hardware names with the shape of an ID, such as H100, are left out and listed in the report.
A file with the same bytes as the plan being imported is left out of the scan, because a plan frozen
into its own archive would otherwise count as the archive naming its IDs. Older snapshots of the plan
stay in: they are the only record of some retired IDs. Retired IDs are not imported as items. A link may point at one; it counts as closed, so it never blocks.
`bocka revive <ID> --parent <ID> --title "..."` brings one back as an open item under its own ID (a held story
returns when its trigger fires): the item file and the list without that line are one write, and undo puts both
back. An ID that was never retired is refused, since new work takes a new ID from `bocka new`.

A bare word becomes a mention when its segment is live in the plan or the word is retired. A segment
is live when the plan defines an ID in it or writes one of its IDs in dotted form.

## Writing

A store with any file that did not load is read-only. That item is invisible to this build, so a new
ID could repeat it and a good link would read as dangling. Every operation is refused, naming the
first bad file and the reason; `bocka check` reports it as an error and the app shows it as a banner.
`bocka export --into` is refused the same way, and export to standard output warns on standard error.
The usual cause is a build older than the store, or a hand edit.

Every change goes through one mutation layer, from the app and the CLI alike. Before validation,
its processes on one machine take an exclusive kernel lock keyed by the store's resolved path.
The lock file lives in the user's cache, outside the plan folder, so it does not sync. The lock
covers validation, file replacement, reload and change-log append. A process waits up to three
seconds, then refuses with "another process is writing this plan; try again" and writes nothing.
The kernel releases the lock when its holder exits, including after a crash. Tests inject a scratch
lock directory through the library or `BOCKA_LOCK_DIR`; every writer sharing a store must use the
same lock directory.

A read keeps what it read for the next one, which then reads only the files that changed. A file
is taken again only while it has the same device, inode, size, modification time and change time
as when it was read, and a file written in the two seconds before the read is always read again.
The window keeps this in memory. The CLI keeps it in `reads/` in Bocka's cache folder
(`BOCKA_CACHE_DIR` moves it), one index per plan path, readable by the user alone and never in the
plan folder. An index that is damaged or belongs to another folder is not used, and deleting it
costs one whole read. A write still compares each file it replaces with the bytes the shown item
was made from, so a stale index cannot cause a write over a newer file.

Each operation validates, then writes temp files and renames them in, touching as few files as it
can. A store
remembers each file's content hash at load; a write re-reads the file first, and if it changed it
writes nothing, reloads and reports "changed on disk". The lock serializes cooperating Bocka
processes on this machine. It does not coordinate other machines or hand edits: those still use
check-then-rename, and a write between the check and rename can be lost. A sync conflict copy must
be merged by hand as described below. New files are created
exclusively, so two writers cannot both take one ID: an exclusive rename, or on a volume without one
(ENOTSUP) an exclusive create written in place, which keeps exclusivity and gives up atomic content.
A write of several files checks them all first and puts back what it did if a later file fails, but
the group is not atomic across a crash. A write that is interrupted between the two leaves its temp file behind, a hidden file named `.<UUID>.tmp` beside the file it was for. It is never read as part of the plan. `bocka check` names each one with its age, and removes those of this naming that are a day old or more, saying which; a younger one may be a write in progress, and a file of any other name is not Bocka's to remove. Nothing is removed from a plan that refuses writes.

Temp files sit beside their target, because a rename must stay on one volume, and are named
`.<uuid>.tmp`. They are removed on failure; a crash can leave one, which the loader ignores and
`bocka check` reports.

## The change log

Every operation appends one line to `log/<YYYY-MM>.jsonl`, in one write, after the files:

    {"actor":"owner","changes":[{"after":"done","before":"open","field":"status","id":"R5.5"}],
     "ids":["R5.5"],"op":"set_status","time":"2026-11-05T10:00:00Z"}

(One line in the file.) `time` is UTC. `changes` holds each changed field of each item, with its
value before and after; a side is absent when the field did not exist. A note has no ID, so its file
stem stands for one, as `02-now-what-is-live`. A body edit carries the whole previous body, so text can
be recovered. An undo is an operation of its own (`undo set_status`).

The log is history, not the source of truth. The store loads and checks with it missing, a line that
does not parse is skipped, and if the line cannot be written the change stands and a warning says so.

One flag reads from it, and never an action: a claim's lease. The clock is the item's latest `claim` or
`renew` entry, and the TTL is its `claim_ttl` change, kept by a `renew` that gives none, else 4 hours. A
`renew` entry changes no file. `bocka active` flags a claim past its lease and nothing is released, so a
lost line costs a flag, or raises one early. The lease is here and not on the item because a field an older
build does not know makes that item fail to load and the whole plan read-only for it.

The actor is `owner` from the app. From the CLI it is `--as`, then `BOCKA_ACTOR`, then the Dojo pane, then
`cli`. Inside Dojo, which `DOJO_PANE` says, the name comes from `dojo panes`, because a pane renamed after it
started keeps the old `DOJO_PANE`. If `dojo` fails or takes over a second, `DOJO_PANE` is the name.

## Sync-folder hygiene

The loader reads only what it owns. It skips dot files, and it never reads a file with the right
ending and the wrong shape: an item stem must look like an ID, a note stem like `<nn>-<lowercase
slug>`, a log stem like `YYYY-MM`. Those are copies a sync client left, such as `R5.5 (conflict).md`
or `R5.5-DESKTOP-1.md`. So is a file whose `id` differs from its stem while that ID's own file
exists, whatever its name. `bocka check` names each one as a warning, because it means two machines
edited at once; merge by hand and delete it.

One limit: a note copy with a lowercase hostname suffix has the shape of a slug, so it is loaded as a
note and not reported.

## Readiness

`bocka ready`, `bocka show` and the app's lists all read one function. An item is exactly one of
these, the first that applies:

1. **closed**: its status is done, declined, deferred or killed.
2. **under a closed item**: an ancestor is declined, deferred or killed. A done ancestor does not hide
   an open child; that is an inconsistency, and `bocka check` warns about it.
3. **has open work below it**: a child is open or partial. A project also lands here with no open
   child, and so does a segment with a closed child or a retired ID below it, because neither is
   picked up itself. A segment that never had children is a leaf like any other item.
4. **held**: the item or an ancestor has `hold`. The nearest holder gives the reason.
5. **blocked**: the item or an ancestor has a `blocked_by` target that is open, partial or deferred.
   Done, declined, killed and retired targets do not block, and neither does a target that contains
   the item, since it can never close first.
6. **needs the owner**: the item or an ancestor has `owner_decision` or `owner_action`.
7. **in progress**: the item is claimed. A claim is not inherited: it covers the item it is on.
8. **ready**.

Markers count too, inherited the same way: `hold` as held, `blocked` as blocked, `owner` as needs the
owner, each with the reason "marked in the plan". They count until they are cleared, whether the item
is reviewed or not, so ticking Reviewed never changes readiness. `bocka set <ID> markers=` clears them,
and so does the marker's remove control in the app.

Until an item is reviewed, its readiness comes from the checkbox alone. Nothing reads the prose, so
an unreviewed item can be ready here while its text says it is closed or parked. The importer never
guesses, and neither does readiness; the reviewed pass settles it. So `bocka ready` lists reviewed
items and ends with a line counting the rest, and `bocka ready --unreviewed` prints those, with the
IDs among their `mentions` that are still open, because one of them may be a blocker nobody has
declared; the item's own ancestors and descendants are left out of that. The app shows both groups, reviewed first, and its count is the reviewed one.

The owner's priority queue comes first: its ready items in the queue's order, reviewed or not,
because the owner putting an item there counts as the read. The rest follow in plan order: projects by
rank, then depth first by rank. `bocka ready --claim` takes the first of them, so an idle worker gets
the first ready item of the queue before anything else. A queued item that is held, blocked, claimed
or waiting on the owner stays in the queue and is left out of Ready until it is ready again.

What needs the owner is listed on the item that asks, once, even when that item has open work below
it and its children inherit the wait. The app groups the list by segment and sorts it by what each
item unblocks: the open items under it, those that name it in `blocked_by`, and so on from each of
those. An answer clears `owner_decision`, `owner_options` and `owner_discuss` and adds one line to the body.

An owner action has two answers of its own in the app. Done closes the item and adds the line
`Owner confirmed, <date>: <the action>` to the body. Problem asks for what went wrong, adds the line
`Owner reported a problem, <date>: <what went wrong> (the step was: <the action>)`, clears the action
and sets `owner_problem`, so the item is ready for an agent again. `bocka waiting` lists those items
in a group of their own and `bocka show` says it.

Nothing may ask the owner to decide without a picklist. Setting or changing `owner_decision` needs two
to four `owner_options` in the same write, in the core, so the command line and the app both meet it,
and `owner_options` cannot be emptied while the question is open. `owner_decision=` clears all three.
A new `owner` marker is refused for the same reason; one that is already there may stay or go, and an
import keeps what a Markdown plan says. `bocka new` and an import never set `owner_decision`. A question
filed before this rule still loads: `bocka check` warns once for each open one, and the app shows
"no options yet". The app always ends the picklist with Answer... for free text and then Discuss.
Items the owner wants to discuss leave the list of what they owe: `bocka waiting` has a group of their
own, and the app's Needs you ends with "You asked to discuss". `owner_action` is not a decision and
needs no picklist.

`bocka check` warns about an open item under a done ancestor, about a `blocked_by` target that is
declined or killed, because that link is stale, and about one that is the item's own ancestor or
descendant, because that link means nothing.

## Claims

A claim says who is working on an item, so two agents do not pick the same thing. It can be taken only
on an item that is ready, which rules out closed items, containers with open work below, and anything
held, blocked or waiting on the owner. Claiming again under the same name changes nothing, and another
name is refused with who has it and since when. Anyone may release, and the change log says who did.

Closing an item drops its claim in the same operation. A hold or an owner field does not: `bocka check`
warns about a claimed item that is no longer workable, and about a claim older than 14 days.

Two writers cannot both win on one machine: the second finds the file changed and is told who has the
item, and each reads the item back after its own write. Claims use the same bounded local lock as
other mutations, including the first format upgrade. Across machines there is no shared lock;
merge sync conflict copies by hand.

## Notes

A note has `title`, `source_commit`, `source_sha256` and `source_lines`, then its body. `<nn>` is the
position in the source; it is not an ID. A note keeps its file name and its `source_` fields through an
edit, as an item does, so `bocka check --source` holds only for a plan as imported.

`bocka note retire` moves a note's file unchanged to `notes/retired/`. The loader does not read
subfolders of `notes/`, a build from before this ignores it too, and so the format version stays. A note
that holds an item's text through `defined_in` cannot be retired. To bring a note back, move the file.

## Pictures

An item's pictures live in `items/<PROJECT>/<ID>/`, a folder beside `<ID>.md`, so the synced plan folder
carries them. An item never changes folder (a move changes `parent` only) and IDs are never reused, so the
folder never moves. The loader of this build and of every build before it skips a name in
`items/<PROJECT>/` that does not end in `.md`, so a plan with pictures opens in any build and the format
version does not change. `make older-build-check OLD=<a bocka from before pictures>` checks it.

The item names each picture by a line of its body, on a line of its own:

    ![<caption>](<ID>/<file>)

The caption is one line with no `]`. `<ID>` is the item whose folder holds the file. No front-matter field
names a picture: a new key would make the item fail to load in an older build. An older build shows the
line as text.

`bocka attach <ID> <file> --caption "..."` copies the file, never moves it. It takes PNG, JPEG, GIF, HEIC
and WebP, read from the file's first bytes and not its name, up to 10 MB. The copy is named
`<YYYY-MM-DD>-<n>-<slug>.<ext>`: the date, a number one past the highest the folder used that day (the
removed pictures count), and the caption in lower-case letters, digits and hyphens (at most 40). A name is
never used twice. The picture and the item are one write, picture first: if the item cannot be written the
picture is taken out again, and undo takes both back.

`bocka detach <ID> <file>` takes the line out of the body and moves the file to `<ID>/removed/`, which no
view shows; undo puts both back. Nothing in Bocka deletes a picture's bytes.

Nothing that loads the plan reads a picture: the load lists each picture folder and stops there. The app
reads one only to draw it, off the main thread and scaled as it is read; a picture the cloud has not
downloaded yet shows as a tile, is asked for, and fills in when it arrives. `bocka show` says "in the
cloud" for such a file and never waits for it.

The change log records an attach as one line, `op: "attach"`, with the body's change and four fields of
the item: `image` (`<ID>/<file>`), `image_caption`, `image_bytes` and `image_sha256`. Never the bytes. A
detach records the same fields with `op: "detach"`.

`bocka check` warns, and never errors, about a line whose file is not in its folder, a file in a picture
folder that no line names (a sync conflict copy, or a line taken out by hand), and a picture folder with
no item.

## Acceptance rule for an import

Every source line belongs to exactly one item or note. Take every note and every item that has
`source_lines` and no `defined_in`, sort by the first line, and concatenate the bodies: the result
is the source file, byte for byte. `bocka import` and `bocka check <dir> --source <plan.md>` read
the files back from disk and test exactly this.
