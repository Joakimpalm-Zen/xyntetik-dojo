# Xyntetik Bocka: the guide

Everything the [README](../README.md) leaves out: each feature in full, what Bocka is not and what is not built, every command, the files, how to build and test it, and what to do when something goes wrong. The rules of the plan folder are in [the file format](format.md).

**Contents:** [What it does, in detail](#what-it-does) · [Limits](#limits) · [Requirements](#requirements) · [Build and run](#build-and-run) · [The CLI](#the-cli) · [Files](#files) · [Troubleshooting](#troubleshooting)

<a id="what-it-does"></a>
## What it does

- **A plan in a folder.** One file per item and per note, and a change log beside them. Put the folder in a synced place such as OneDrive or iCloud Drive and that is your backup; a file the cloud has not downloaded yet is fetched first instead of hanging the app.
- **What can be worked on now.** `bocka ready` lists the reviewed items nothing blocks, in plan order, and `bocka waiting` lists what needs you and what is held or blocked, with the reason. Each row says how many open items it unblocks.
- **A priority queue.** `bocka prio <ID>` puts an item in your priority queue, at the end, `--first`, or `--before` or `--after` a queued item, and `--off` takes it out; `bocka prio` lists the queue in order with each item's state. `ready` and `prime` show the queue's ready items first, and `ready --claim` takes the first of them. The queue is an order, not a lock: every item can still be claimed and worked as before. Closing an item takes it out.
- **Claims with a lease.** `bocka claim <ID> --as <name>` says who has an item, so it leaves `ready` and shows in `active`. A claim not renewed within its lease (4 hours unless `--ttl` says otherwise) is flagged, never released by itself: a person decides.
- **Questions for you, with the answer first.** An agent asks with `owner_decision` and two to four `owner_options`, the recommended one first and each with its reason. The app shows them as buttons under Needs you, and your click is written into the item for the agent to read.
- **Holds and dates.** `hold="why" hold_until=2026-12-15` keeps an item out of `ready` until that date, and `bocka due` lists it when the date comes. `verified=today` records that an item's premise was checked, and `due` lists it again once that check is 30 days old.
- **A done carries its proof.** The command refuses `status=done` without `evidence=`: a pull request, a commit, a test or a file. `tools/check-evidence` asks GitHub whether each one really merged; Bocka itself never reads git.
- **A brief for each session.** `bocka prime --as <name>` prints what that agent holds, the next items ready for it and the rules for working an item, short enough to run from a session-start hook.
- **What changed since you looked.** `bocka changes --as <name>` lists what others changed since that agent last looked: a hold set or removed, a status, your answer to a question, a claim taken or released, a move. Each change shows once, yours starred, and `bocka prime` opens with the same list.
- **Pictures in an item.** `bocka attach <ID> <file> --caption "..."` copies a screenshot or render into the item's own folder in the plan, so it syncs with the plan. The app shows it where the text names it, at the history entry that added it, and beside the answers or the Done button in Needs you; a click opens it full size. A picture the cloud has not downloaded yet shows as a tile and is fetched in the background.
- **The window.** The views and projects, the items, and one item with its history. Changes in the app undo with Cmd-Z, and a file changed on disk while you edit is never overwritten.
- **From a pane on another host.** In [Dojo](https://github.com/Joakimpalm-Zen/xyntetik-dojo), a pane on another machine runs `dojo relay claim <ID>` and a few more. The change log names the pane, and a relayed message is never taken as your approval.
- **Reads for scripts.** Eleven commands take `--json` and print one object each, and `bocka export` writes the open items as Markdown for a reader with no Bocka.

<a id="limits"></a>
## Limits

### What Bocka is not

Bocka is not a team tracker. There are no accounts and no server. Two machines share a plan through whatever syncs its folder, and then there is no lock across machines, so a sync conflict copy is merged by hand; or one machine holds it and the other [asks it over ssh](#a-plan-on-another-machine). A plan folder is never mounted from another machine. The app and the command are macOS only and built from source. Bocka does no git; the change log in the folder is the history.

<a id="not-built"></a>
### Not built

- A lock across machines. Two machines editing at once leave a sync conflict copy, which `bocka check` names; merge it by hand. A copy of the change log is the exception: the next change folds its lines back into the log and removes it.
- Git. Bocka records the proof of a done and never reads git; `tools/check-evidence` asks GitHub.
- Accounts, permissions, a server or a web view.
- Releasing a claim by itself, when its lease runs out.
- Telling a session of your change in the window. The app hands each line to Dojo's `dojo send`, which takes it only from a Dojo pane today; until Dojo has a route for tools outside it, nothing is sent and `bocka changes` carries the change.
- An app or a command for Windows, and a download: both windows are built from source.

<a id="requirements"></a>
## Requirements

- On a Mac: macOS 14 or later, with the Command Line Tools. Xcode is not needed, and there are no third-party dependencies.
- On Ubuntu: 24.04 or later, a Swift toolchain, and GTK 4 with its headers (`libgtk-4-dev`) for the window.
- For `tools/check-evidence`: the GitHub CLI, `gh`, signed in, and your map of projects to repositories in `~/.config/bocka/evidence-repos` (`tools/evidence-repos.example` shows its lines).
- For the relay: Xyntetik Dojo.

<a id="build-and-run"></a>
## Build and run

    make test          # run the tests
    make selftest      # drive every flow of the app with no person and nothing on the screen; exits 0 when all steps pass
    make run           # build build/XyntetikBocka.app and open it on build/import, read-only
    make import        # import the sample plan in sample/ into build/import and check it (PLAN= and ARCHIVE= name your own)
    make trial         # open the app on build/trial, an editable copy of the import
    make trial-reset   # delete the trial copy
    make cert          # a signing certificate, so macOS remembers folder access across rebuilds

On Ubuntu `make test` is the same, and the window has its own targets:

    make linux         # build the window, xyntetik-bocka
    make linux-install # put it in ~/.local with a launcher for the applications menu
    make linux-deb     # build a .deb of the window and the command

Imported data stays in `build/` and is not committed. The app's `--shot /absolute/path.png` mode draws the window off screen into a picture, `--shot-size 960x600` sets its size, and `--store /path/to/scratch-plan` points it at a scratch copy.

<a id="the-cli"></a>
## The CLI

    bocka init <dir> [--name "..."]
    bocka use <dir>
    bocka where
    bocka rename "<name>"
    bocka import <plan.md> --out <dir> [--archive <dir>] [--writable] [--name "..."]
    bocka check [<dir>] [--source <plan.md>]
    bocka show <ID>
    bocka list [--project R]
    bocka ready [--unreviewed] [--project R] [--runs-on <name>] [--limit <n>] [--claim [--ttl 4h]]
    bocka prio [<ID> [--first | --before <ID> | --after <ID> | --off]]   the priority queue, in order, or a mark
    bocka waiting [--project R]
    bocka active [--project R]
    bocka prime [--as <name>] [--limit <n>]   a session's brief: what changed since you looked, your claims, what is ready, the rules
    bocka changes [--as <name>] [--since <2h | time>] [--all] [--limit <n>]   what others changed since you last looked
    bocka coordinator [<pane> | --clear]   the Dojo pane told of your changes when no claim holder can be
    bocka due [--project R]          holds whose wake date came and verifications that expired
    bocka claim <ID> [--ttl 4h]      the holder claiming again renews; 4h unless --ttl says otherwise
    bocka release <ID>
    bocka export [--project R] [--runs-on <name>] [--bodies] [--closed-days <n>] [--into <file>]
    bocka notes
    bocka note <n | text>
    bocka note set <n | text> [title=...] [body=...] [body+=...] [replace_body=...]
    bocka note retire <n>            moves the note to notes/retired/, out of every view
    bocka log [<ID>] [--since <date>] [--limit <n>]
    bocka set <ID> status=<status> [note="..."] [evidence=pr:<n>,commit:<sha>,...]   a done needs evidence
    bocka set <ID> [title=...] [size=...] [body=...] [runs_on=a,b] [repos=a,b] [reviewed=true] [markers=a,b]
    bocka set <ID> body+="..."       adds a paragraph to the body
    bocka set <ID> body="..."        replaces the body, refused if it keeps under half the old words
    bocka set <ID> replace_body="..."    replaces the body whatever it held
    bocka set <ID> hold="reason"     hold= releases it; the same for owner_action=
    bocka set <ID> hold="why" hold_until=2026-12-15   a hold that comes back on a date (bocka due)
    bocka set <ID> verified=today [verify_every=30d]   the premise was checked; it expires after the interval
    bocka set <ID> owner_problem=    clears the owner's report of a problem, once it is dealt with
    bocka set <ID> owner_decision="Which?" owner_options="Recommended :: why | Other"   owner_decision= clears both
    bocka set <ID> owner_options="A | B"     new answers for an open question
    bocka search <text>              items by ID, title or body, then notes by title or body
    bocka new --parent <ID> --title "..." [--size M]
    bocka revive <ID> --parent <ID> --title "..." [--body "..."] [--size M]   an archived item back under its own ID
    bocka project new <LETTERS> "<title>"
    bocka move <ID> --parent <ID> [--before <ID> | --after <ID>]
    bocka link <ID> blocked_by|same_as|related <ID>
    bocka unlink <ID> blocked_by|same_as|related <ID>
    bocka attach <ID> <picture> --caption "..."   copies a PNG, JPEG, GIF, HEIC or WebP (at most 10 MB) beside the item
    bocka detach <ID> <file>         takes a picture out of the text and moves it to the item's removed folder

Commands find the plan through `--dir <dir>`, then `BOCKA_STORE`, then the folder chosen in the app or with `bocka use`; `bocka where` says which and why. A write takes `--as <name>` for the change log, and a refused write prints one line saying why, with a non-zero exit. The app finds its plan the same way, with `--store <dir>` as the flag, and `--select <ID>` opens it on one item.

Until an item is reviewed, `ready` counts it and leaves it out; `--unreviewed` lists those. `ready --claim --as <name>` picks and claims the first eligible item in one locked step, so two agents on one machine never take the same item. A done needs `evidence=` (`pr:`, `commit:`, `test:`, `file:`, or `none` with a `note=` saying why). `bocka import` carries a Markdown plan's text over byte for byte and lists what it could not classify in `import-report.md`; it never guesses. The projects are the ones the plan lists under its `Projects` heading, or else the ones its segment headings name. The rules are in [docs/format.md](format.md).

### What changed, and who hears of it

`bocka changes --as <name>` lists, newest first, what anyone but that agent changed since its last look, one line per item per change, with your changes starred:

    * 11-10 20:55 owner W3 hold removed
      11-10 19:02 agent-2 M2.1 status: open to done; evidence: [pr:35]; released (was agent-1)

It lists status, evidence and status notes, holds and their dates, questions for you and your answers, owner actions and problems, claims, titles, moves and reviews, and new items. A body edit shows only with `--all`. The first look lists the last day. The text stops at 50 lines (`--limit` changes it) and its last line says how to list the rest; `--json` has them all. Each look moves that agent's place, kept on this Mac in `~/.config/bocka/changes/`, never in the plan; it remembers the lines of the two days before it, so a line that a sync client brings in late, with an older time, still shows once. `--since 2h` or `--since 2026-11-10T15:00Z` lists from a time and leaves the place where it is. `bocka prime` opens with the same list, your changes first, and moves the same place.

When you change an item in the window, the app gathers your changes for five seconds and hands one line per change to the session that should act on it: the item's claim holder, when the claim was made in a Dojo pane on this Mac under that pane's own name (the claim's log line names the pane), else the coordinator set with `bocka coordinator <pane>`. Nobody named, nothing is sent. The line goes to `dojo send <pane> -`. For messages from the window, enable [sending from outside Dojo](../../docs/guide.md#sending-from-outside-dojo-off-unless-you-set-it-up) on that machine. This switch lets other programs running as you send messages too. A missing or unresponsive `dojo` never holds up the window.

### Dojo's live link

When an agent runs Bocka in a [Dojo](https://github.com/Joakimpalm-Zen/xyntetik-dojo) pane, the pane shows what it holds. A claim, a release, a close or `bocka prime` there sets the pane's label to the items that pane has claimed (`M2, W3`) with `dojo label`. The label shows beside the pane's name in Dojo, and Dojo turns it coral when the pane has been idle for ten minutes. A brief puts the label back after Dojo restarts, since Dojo keeps labels only while it runs. A claim counts for a pane only when it is made under the pane's own name: a coordinator that claims for another worker from its own pane (`--as helper`) leaves its label as it was, and In progress shows no pane for that claim. A change you make in the window reaches the label at the agent's next Bocka command in that pane.

In progress shows, under each claim made in a Dojo pane on this Mac, that pane as Dojo sees it now: working, idle, at a permission prompt, exited, or not open. Bocka reads Dojo's `~/.dojo/live.json` every five seconds. Coral words mean the pane may have stopped with the item in hand: idle ten minutes or more, exited, or closed. With no Dojo running, or for a claim made outside a pane, the card shows nothing extra. A pane on another host claims through the relay, which cannot set that pane's label, so its claims show in In progress but not on the pane.

### JSON reads

`list`, `show`, `ready`, `waiting`, `active`, `log`, `search`, `prime`, `due`, `changes` and `prio` take `--json`. Each prints exactly one JSON object and a newline; warnings and errors stay on stderr, and a refused command prints no JSON. Every object has `schema_version: 1` and `command`, and item fields use the store's names.

| Command | Payload |
|---|---|
| `list` | `items`, in plan order including project headers |
| `show` | `item`, or `retired: {id, files}` for a retired id |
| `ready` | `items` (the priority queue's ready items first), `reviewed`, `total`, `remaining`, `priority`, `not_reviewed`, `in_progress` |
| `waiting` | `needs_owner`, `discussions`, `owner_problems`, `held`, `blocked` |
| `active` | `items`, with lease renewal, TTL seconds and overdue seconds |
| `log` | `entries`, with the log's typed field changes |
| `search` | `items`, `notes`, `total` and `remaining` |
| `prime` | `name`, `claims`, `priority`, `ready`, `ready_total`, `changes` and `rules` |
| `prio` | `items`, the priority queue in order, and `total` |
| `due` | `items`, each with `due`: `kind`, `date` and `days_over` |
| `changes` | `name`, `total` and `changes`, each with `time`, `actor`, `op`, `id`, `owner`, `text` and `fields` |

### A plan on another machine

A plan folder is opened by one machine: the one whose disk holds it. A folder on a network mount (SMB, NFS, sshfs and the like) is refused, by the window and the command alike, with a line that says why and what to do instead: a mount goes through the second machine's own file cache, which can show another file's bytes under a name, and the write lock is one machine's. The rule has no exception for a machine that is alone on such a folder: a home folder that is itself served over NFS cannot hold a plan, since Bocka cannot tell that from two machines on one folder. Keep the plan on a disk of the machine. From another machine, name the plan by where it is, in the window with **Open a Plan on Another Machine** (the File menu, or the page with no plan open) or from the command line:

    bocka use ssh://user@host/path/to/plan

Every `bocka` command on that machine then runs on the plan's host and brings back what it printed and how it ended. It goes over the system's own `ssh` with the keys you already have: Bocka keeps no credential, asks for no password (a login that needs one fails with ssh's reason), and gives up on a host that does not answer in ten seconds. A run of commands shares one login for a minute (OpenSSH's connection sharing, with its socket in your cache folder). On the host, ssh starts `bocka remote`, which reads a request as a line of JSON on its standard input; no word of yours is ever on a command line there.

- The host's `bocka` must be on the PATH of a login without a terminal, or in `~/.local/bin`. Anywhere else, name it: `ssh://user@host/path/to/plan?bocka=/full/path/to/bocka`.
- `--dir` and `BOCKA_STORE` work as before and come first, in that order, before the plan chosen with `bocka use`. A folder there is a plan on this machine, so `--dir <folder>` works on a local plan beside a remote one, and so does a folder given to `bocka check` as its argument, which names the plan as `--dir` does; an `ssh://` place there is another plan on a host.
- The name in the change log is `--as`, else this machine's `BOCKA_ACTOR` or Dojo pane name. A claim made this way is not tied to a pane, as with the relay below.
- Three commands name a file of the machine they run on and are refused for a plan elsewhere: `attach`, `export --into` and `check --source`. Run them on the host. `init`, `import` and `use` always work on this machine.
- With the host away a command ends with `cannot reach the plan's host` and ssh's reason, exit code 255, and nothing is kept to send later. A plain read (`list`, `show`, `ready`, `waiting`, `active`, `log`, `search`, `due`, `notes`, `export`) answers from this machine's copy when there is one, and says so on standard error with the time the copy was filled.

`bocka copy` fills this machine's copy of the plan and prints where it is: a folder in your cache (`BOCKA_CACHE_DIR` moves it), read-only, that says where it is from and when it was filled. Whether anything changed is asked cheaply first: a token from every plan file's length and time, so a file rewritten by hand shows too. The host then sends a list of the plan's files with the sha256 of each, taken under its write lock so it is one moment; this machine fetches what its last complete fill does not vouch for, checks every file against its sha256 before the file takes its name, and removes what the host no longer has. A file that does not check is not kept, and the copy stays as it was. The change log only grows, so it is fetched from where the copy's ends, and whole if the result does not check. The whole fill is one login. `bocka where` names the copy and its time. Nothing writes to a copy: every change is made on the host.
- `BOCKA_SSH` names a program to run in place of `ssh`, as `GIT_SSH` does for git.

The window opens such a plan too, chosen there or with `bocka use ssh://...` (or named with `--store` or `BOCKA_STORE`). It draws from this machine's copy and brings the copy up to the host when it opens. Every change you make is done by the host: while it is on its way a line at the foot says `Sending to <host>.`, and the item on the screen changes when the host has made the change and the copy is filled, not before. The window goes on drawing meanwhile; a second change asked for before the first is back is refused with a line saying so. If the host is slow the line counts the seconds, and says when the window gives up. If the host refuses, the reason shows as any refusal does and what you typed stays in its field. One refusal is new: an item that someone changed on the host after the window read it is not written over; the window then shows it as it is, and you make the change again.

Every five seconds the window asks the host whether anything changed, as it reads Dojo's list of panes, and fills the copy when it did. While the host does not answer, a line says so with the time of the last fill, the copy stays on the screen and every control that writes is off; nothing is kept to send later. A host that stops answering in the middle of a request is given up on after twenty seconds. The first time a plan is opened the whole of it is fetched, which for a large plan takes as long as the network needs: the window is up meanwhile and says how far the fetch has come, in files and megabytes of the total. On a later open the copy from before shows at once while the window asks the host for what changed.

### From a pane on another host

`make install-cli` leaves `bocka-relay` beside `bocka`. With its absolute path in Dojo's `~/.dojo/relay`, a pane on another host runs:

    dojo relay claim <ID>
    dojo relay release <ID>
    dojo relay show <ID>
    dojo relay ready
    dojo relay active
    dojo relay changes
    dojo relay set <ID> status=<status> [note="..."]
    dojo relay set <ID> body+="..."

Nothing else gets through: no flags, so no other plan folder and no other name, and no owner field, hold, review or replaced body. The pane's name comes from Dojo, never from the words. Relayed text says `Relayed from <pane>:`, a relayed status does not close an item that waits on you or is held, and a pane named `owner` is refused.

<a id="files"></a>
## Files

In the plan folder ([the format](format.md)):

    bocka-store                the marker: format version and name
    items/<PROJECT>/<ID>.md    one file per item, under its project
    items/<PROJECT>/<ID>/      the item's pictures, and removed/ for the ones taken out
    notes/<nn>-<slug>.md       text that belongs to no item
    log/<YYYY-MM>.jsonl        the change log, one line per change
    READONLY, TRIAL            markers: every write refused, or the app's trial banner

On this Mac, in `~/.config/bocka/` (`BOCKA_CONFIG_DIR` moves it): `store`, the plan folder chosen, or the `ssh://` place of a plan on another machine; `recent`, the last eight; `last-look`, when you last looked at each plan, kept per machine so the plan is not written; `changes/<agent>`, where each agent last looked; `coordinator`, the pane per plan that hears of your changes; `evidence-repos`, your map of projects to repositories for `tools/check-evidence`, which you write yourself; `machine`, a random name for this Mac that goes with a claim's pane, so a pane of the same name in another machine's Dojo is never taken for it. The write lock is a file in your cache folder, outside the plan, so it never syncs. The cache folder (`BOCKA_CACHE_DIR` moves it) also holds the copies of plans on other machines and the sockets of the shared ssh logins: all of it can be made again.

<a id="troubleshooting"></a>
## Troubleshooting

- **The window is empty.** No plan folder is chosen: open one, create one or import a plan. `bocka where` prints the folder the command uses and where that choice came from.
- **"is on a network mount".** The folder is another machine's, reached through a mount. Bocka does not open a plan there: see [a plan on another machine](#a-plan-on-another-machine). If you opened your plan through a mounted share until now, this is what you see after the update, in the window and from every command, and nothing of the plan has changed. One step: choose the plan by its address instead, `bocka use ssh://user@host/path/to/plan` with the folder's path on the machine that holds it, or Open a Plan on Another Machine in the window. The mount is not needed any more.
- **A write is refused.** The command prints why. A `READONLY` file in the folder refuses every write; an import is read-only unless `--writable`.
- **"changed on disk".** Another writer changed the file since it was read. Nothing was written; look at the item again and repeat the change.
- **"another process is writing this plan".** Another `bocka` or the app holds the lock for a moment; try again.
- **A plan in a cloud folder is slow to open.** Files the cloud has not downloaded are fetched first. Keeping the folder on this device avoids the wait.
- **macOS asks for folder access after every rebuild.** Run `make cert` once, so the builds share a signature.
