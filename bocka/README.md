<p align="center">
  <a href="https://xyntetik.com">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="packaging/readme/header-dark.svg">
      <img src="packaging/readme/header-light.svg" alt="Xyntetik Bocka" width="300">
    </picture>
  </a>
</p>

<p align="center">
  <b>One plan that you and your coding agents both work from.</b>
</p>

<p align="center">
  <a href="https://xyntetik.com">xyntetik.com</a> ·
  <a href="https://github.com/Joakimpalm-Zen/xyntetik-dojo">Xyntetik Dojo</a> ·
  <a href="https://github.com/Joakimpalm-Zen/xyntetik-runner">Xyntetik Runner</a> ·
  <a href="docs/guide.md">The guide</a> ·
  <a href="docs/guide.md#the-cli">The CLI</a>
</p>

<p align="center">
  <img src="packaging/readme/window.png" alt="The Bocka window on an example plan: the views and projects on the left, the items of one project in the middle with an agent's claim and a hold, and on the right an item asking the owner where the new site should run, with the recommended answer first" width="900">
</p>
<p align="center"><sub>An example plan: an agent has claimed one item, one is held until a date, and the owner is asked a question with the recommended answer first.</sub></p>

Every coding agent you run keeps its own idea of what comes next. Two of them
pick up the same task, one calls something done that never merged, and the
questions they have for you scroll away in a terminal. Bocka gives you and them
one plan: small text files in a folder you choose, a window for you on macOS
or Ubuntu and a `bocka` command for them, both reading and writing the same items.

- **What can be worked on now.** `bocka ready` lists the items nothing blocks, in plan order, each with how many it unblocks; `bocka waiting` lists what needs you and what is held.
- **Your priority queue.** Mark the items that matter most, in your order, from the app or with `bocka prio <ID>`. Ready and each agent's brief show the queue first, and an idle agent takes its first ready item. It is an order, not a lock: everything else can still be picked up.
- **Claims that stick.** An agent claims an item and it leaves `ready`. `ready --claim` picks and claims in one locked step, so two agents on one machine never take the same one, and a lease that runs out is flagged for you instead of released behind your back.
- **Questions with the answer first.** An agent asks with two to four options, the recommended one first and each with its reason. You answer with one click under Needs you, and the agent reads your answer from the item.
- **Pictures where you decide.** `bocka attach <ID> <file> --caption "..."` puts a screenshot or render in the item, in the plan folder beside it. You see it in the item, in its history and beside the answers under Needs you; a click opens it full size.
- **Evidence.** Agents closing an item supply a pull request, commit, test or file as evidence. Where none applies, use `evidence=none` and a `note=` explaining why. `tools/check-evidence` checks pull requests and commits against GitHub.
- **A brief for every session.** `bocka prime --as <name>` prints what that agent holds, what is ready for it and the rules for working an item, short enough to run from a session-start hook.
- **Nothing changes unnoticed.** `bocka changes --as <name>` lists what others changed since that agent last looked, once each and yours starred: a hold you removed, a question you answered, an item closed. The brief opens with it.
- **Holds with dates.** An item can wait until a date, and `bocka due` brings it back when the date comes.
- **Plain files you own.** One file per item and a change log beside them. Put the folder in iCloud Drive or OneDrive and that is your backup. Edits in the window undo with Cmd-Z, and a file changed on disk while you edit is never overwritten.
- **From other machines, through Dojo.** A pane in [Dojo](https://github.com/Joakimpalm-Zen/xyntetik-dojo) on another host claims, reads and updates items with `dojo relay`; the change log names the pane, and a relayed message is never taken as your approval.
- **One plan, several machines.** The plan lives on one machine's disk. From another machine, open it by its address, `ssh://user@host/path/to/plan`, in the window or with `bocka use`: every change is made on the plan's own machine over your `ssh`, and you read from a checked copy when that machine is away. A plan folder reached through a mounted share is refused, because two machines writing one folder that way lose changes.
- **Reads for scripts.** Eleven commands take `--json`, and `bocka export` writes the open items as Markdown for a reader with no Bocka.

The name is Swedish. "Bocka" means to bow, which is how you enter a dojo, and "bocka av" means to tick something off a list.

<a id="install"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> Install

Build it from source. On a Mac: macOS 14 or later and the Command Line Tools (no Xcode, no third-party dependencies). On Ubuntu: 24.04 or later, a Swift toolchain and `libgtk-4-dev`.

    make install       # the window and `bocka` on your PATH: into /Applications on a Mac, into ~/.local on Ubuntu, with a launcher
    make install-cli   # only `bocka` (and `bocka-relay`), into ~/.local/bin (BINDIR=... to change)

The first time, the app has no plan folder and offers to open one, create one or import a Markdown plan. From the command line, `bocka init <dir> --name "..."` makes one and `bocka use <dir>` chooses it.

<a id="details-and-limits"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> Details and limits

[The guide](docs/guide.md) has the rest, including what Bocka does not do:

- [Each feature in full](docs/guide.md#what-it-does), and [what Bocka is not and what is not built](docs/guide.md#limits)
- [Every command](docs/guide.md#the-cli), [the JSON reads](docs/guide.md#json-reads) and [what a pane on another host may do](docs/guide.md#from-a-pane-on-another-host)
- [The files](docs/guide.md#files) and [the file format](docs/format.md)
- [Requirements](docs/guide.md#requirements), [build and test](docs/guide.md#build-and-run), and [troubleshooting](docs/guide.md#troubleshooting)

<a id="license"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> License

[Apache 2.0](LICENSE). Built in Sweden by [Xyntetik](https://xyntetik.com).
