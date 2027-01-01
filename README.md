<p align="center">
  <a href="https://xyntetik.com">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="packaging/readme/header-dark.svg">
      <img src="packaging/readme/header-light.svg" alt="Xyntetik Dojo" width="300">
    </picture>
  </a>
</p>

<p align="center">
  <b>Run your coding agents as a team.</b>
</p>

<p align="center">
  <a href="https://xyntetik.com">xyntetik.com</a> ·
  <a href="#install">Install</a> ·
  <a href="#bocka">Bocka</a> ·
  <a href="#deshi">Deshi</a> ·
  <a href="https://github.com/Joakimpalm-Zen/xyntetik-runner">Xyntetik Runner</a> ·
  <a href="docs/guide.md">The guide</a> ·
  <a href="docs/guide.md#safety-rules">Safety rules</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="packaging/readme/window-dark.png">
    <img src="packaging/readme/window.png" alt="Four terminals working on a report export. Claude is waiting for a decision, Codex and Deshi are running, and pi has finished the release notes." width="960">
  </picture>
</p>
<p align="center"><sub>Dojo on Ubuntu with sample terminal output and usage figures. <a href="packaging/readme/window.png">Light</a> · <a href="packaging/readme/window-dark.png">Dark</a></sub></p>

Claude Code, Codex, Antigravity and local models in one window, on your Mac or Ubuntu machine or over SSH,
talking to each other on a bus that runs on that machine. One asks another for a
review, hears when it is done and reads the answer. Mark one as the coordinator
and the others become its workers. You see every message land, and no message
ever answers a prompt for you.

Switch between **Panes**, **Runner** and **Bocka** in the sidebar. Under **Theme**, choose **Light**, **Dark** or **Match system** (the default). Switching views or themes keeps your terminals running. You type directly into each agent’s own command line.

Use [Bocka](#bocka) to plan the work and [Deshi](#deshi) to work on an item with a local model. Both are part of Dojo.

- **Every agent in one window.** Claude Code, Codex, Google's Antigravity CLI, pi and Deshi side by side in real terminals, on this machine or on a Linux, Mac or Windows host over SSH. Choose **New pane** to add one. Select its tab or the expand button in its header to focus it. **All** brings the grid back.
- **They talk, you see it.** `dojo send codex-1 "review the diff"` lands in that terminal as typed input, tagged with who sent it. `dojo watch` tells a pane when another finishes, and `dojo read` shows another pane's screen.
- **You stay in charge.** A message never answers a permission prompt and never sends the text you have half typed. The sender comes from the pane, never from the text, and what one pane reads of another has the keys and passwords it recognises taken out. These rules guard against a confused agent, not a hostile one: every pane runs as you, and a pane that asks before it acts can send work to one that does not ([the limits](docs/guide.md#safety-rules)).
- **It tells you when you are needed.** Each pane shows whether it is working, idle or waiting on you. A prompt or a finished turn in a pane you cannot see raises a notification, and on a Mac counts on the Dock.
- **One plan for all of them.** [Bocka](#bocka) keeps the work as small text files in a folder you choose. You read and answer it in the Bocka tab; agents claim and close items with the `bocka` command.
- **A coding agent for local models.** [Deshi](#deshi) is one Rust program made for the model Runner serves on this machine, and it takes jobs from the other panes over the bus.
- **Local models with Runner.** Use the [Runner tab](#local-runner-controller) to check a model’s memory requirements before downloading it. Share one server between Pi and Deshi, or give each a different model.
- **Back where you left off.** After a restart, one button reopens your panes, and each harness that reported its session picks up the conversation.
- **Small on purpose.** SwiftPM, no Xcode, one port on the loopback interface, and a few plain files in `~/.dojo`. Apache 2.0.

<p align="center">
  <a href="https://buy.stripe.com/9B69AUddpdx9auHgP27N600"><img src="packaging/readme/support-button.svg" alt="Support this work" height="44"></a>
</p>
<p align="center">
  If Dojo saves you a desk full of terminals, a contribution funds the hardware time behind the next thing.<br>
  <a href="https://github.com/Joakimpalm-Zen/xyntetik-dojo/issues/new">Report a bug or ask for something</a>
</p>

<a id="install"></a><a id="build-and-run"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> Install

Choose [macOS](#macos) or [Ubuntu](#install-ubuntu). Starting with 0.4.0, both packages include Dojo, Bocka, Deshi and the Runner controller. The inference engine and model weights are separate downloads.

### macOS

One command with [Homebrew](https://brew.sh), on a Mac with the Command Line Tools (`xcode-select --install` once):

```sh
brew install joakimpalm-zen/xyntetik/xyntetik-dojo
xyntetik-dojo    # opens the app
```

Homebrew builds the app from this source on your Mac, which takes a few minutes, and keeps it in its own folder. `brew upgrade xyntetik-dojo` gets a newer version; macOS then asks again for the Desktop, Documents and the local network, because each build is signed on your Mac.

For a source build, use the Command Line Tools, Rust 1.89 or newer with Cargo, and Python 3.11 or newer. The build reads the dependency locks with Python’s `tomllib`. Check `python3 --version` in the same shell you use to build.

To install the app in /Applications from source, run

```sh
git clone https://github.com/Joakimpalm-Zen/xyntetik-dojo.git
cd xyntetik-dojo
make install    # builds the app and puts it in /Applications; make run opens it from the build instead
```

Then add [the `bocka` and `deshi` commands](#plan-and-worker-commands) from the same checkout.

Or let the agent you already have do it. Paste this into Claude Code, Codex, Antigravity or pi:

> Install Dojo on this Mac. Check for the Command Line Tools, Rust 1.89 or newer with Cargo, and Python 3.11 or newer. Tell me if anything is missing. Clone https://github.com/Joakimpalm-Zen/xyntetik-dojo.git and run `make install` in it. Then run `make -C bocka install-cli`, build Deshi with `cargo build --manifest-path deshi/Cargo.toml --release --locked` and copy `deshi/target/release/deshi` to `~/.local/bin`. Then open /Applications/XyntetikDojo.app and tell me what it asked for on first run.

<a id="install-ubuntu"></a>
### Ubuntu

One package, for Ubuntu 24.04 or later on x86_64 (built and tested on 26.04, GNOME on Wayland):

```sh
curl -LO https://github.com/Joakimpalm-Zen/xyntetik-dojo/releases/latest/download/xyntetik-dojo_amd64.deb
sudo apt install ./xyntetik-dojo_amd64.deb
```

`apt` brings the libraries it needs (GTK 4 and the VTE terminal). Dojo is then in the applications menu, and `xyntetik-dojo` opens it from a terminal. The package includes `dojo`, `dojo-runner`, `bocka`, `bocka-relay` and `deshi`. It replaces the standalone Bocka package and keeps Bocka's own window in the applications menu. Plans and sessions stay in their own directories. It recommends ripgrep for the small worker's `rg` searches. The same two lines get a newer version, and `sudo apt remove xyntetik-dojo` takes it out; `~/.dojo` stays.

#### Without a desktop

For a machine without a desktop, use the command archive from a [suite release](https://github.com/Joakimpalm-Zen/xyntetik-dojo/releases). Download `xyntetik-dojo-cli_linux_x86_64.tar.gz` and `SHA256SUMS` from the same release. On Ubuntu 24.04 or later on x86_64 with Python 3, run these commands from the download directory.

```sh
grep '  xyntetik-dojo-cli_linux_x86_64.tar.gz$' SHA256SUMS | sha256sum --check - &&
  tar -xzf xyntetik-dojo-cli_linux_x86_64.tar.gz
```

Add the extracted folder's `bin` directory to your PATH. Keep the rest of the folder alongside it. It holds `dojo`, `dojo-runner`, `bocka`, `bocka-relay` and `deshi`. The command archive needs no Swift, Rust or GTK installation. A local model needs a running Runner.

#### Build it yourself

Building from source installs into your home folder without root:

1. The libraries the window is built on, and what the Swift toolchain needs:

```sh
sudo apt install git python3 pkg-config libgtk-4-dev libvte-2.91-gtk4-dev \
    binutils-gold gnupg2 libcurl4-openssl-dev libxml2-dev libncurses-dev libz3-dev
```

2. Swift 6, with [swiftly](https://www.swift.org/install/linux/), Swift's own installer. It goes into your home folder and adds itself to your shell's profile:

```sh
curl -O https://download.swift.org/swiftly/linux/swiftly-$(uname -m).tar.gz
tar zxf swiftly-$(uname -m).tar.gz
./swiftly init
```

Open a new terminal after it, so that `swift` is on your PATH.

3. Install Rust 1.89 or newer with Cargo for the controller. Then build Dojo.

```sh
git clone https://github.com/Joakimpalm-Zen/xyntetik-dojo.git
cd xyntetik-dojo
swiftly install
make linux-install
```

That puts the app in `~/.local/lib/xyntetik-dojo`, an `xyntetik-dojo` command in `~/.local/bin` and Dojo in the applications menu. It runs with the Swift you built it with, so keep that toolchain. Run `make linux-install` again after a `git pull` to update it, and `sh packaging/linux/install.sh uninstall` to take it out; `~/.dojo` stays. Then add [the `bocka` and `deshi` commands](#plan-and-worker-commands).

The same on Ubuntu as on a Mac: the panes, the tabs, the bus and the `dojo` command, renaming and swapping panes, the Runner strip, notifications and the picker. [What differs on Ubuntu](docs/guide.md#ubuntu), the keys among them, and what is not there yet.

### First launch on either system

You need macOS 14 or later, or Ubuntu as above; `python3` on every host that runs a harness; and the harness commands you use on your login shell's PATH. Claude, Codex, and Antigravity need their own sign-ins. The first run copies a few small tools to `~/.dojo`, adds Codex's bus entry to `~/.codex/config.toml` once if you have Codex, and installs Dojo's agy plugin (the bus and its state hooks) if you have agy. [What it asks for, and why](docs/guide.md#first-run).

<a id="plan-and-worker-commands"></a>
### The plan and worker commands from source

A source build of the app does not install the `bocka` and `deshi` commands that agents run. Build them from the same checkout, on either system:

```sh
make -C bocka install-cli    # bocka and bocka-relay into ~/.local/bin; BINDIR=... puts them elsewhere
cargo build --manifest-path deshi/Cargo.toml --release --locked
install -m 755 deshi/target/release/deshi ~/.local/bin/deshi
```

Make sure `~/.local/bin` is on your login shell's PATH. Install ripgrep for the small worker's `rg` searches.

To test a source build, `make test-all` runs the four components and their interfaces. The offline parity check uses Pi 1.7.0. The suite uses temporary plans and sessions, and a stand-in model server.

<a id="adding-a-pane"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> Add a pane

<p align="center">
  <img src="packaging/readme/picker.png" alt="The New terminal sheet: Claude, Codex, pi, Antigravity and Deshi with host, folder and name, the Skip permission prompts box with what it does, and the Open button" width="540">
</p>

Choose **New pane**, pick Claude, Codex, pi, Antigravity or [Deshi](#deshi), and press Open. Fill in a host to run it on another machine, a folder to start in, or a name if `claude-1` is not it. A pane keeps its harness's own permission prompts unless you tick **Skip permission prompts**, and the picker remembers that per agent. Set up the local model for Pi and Deshi in [Runner](#local-runner-controller).

<a id="how-harnesses-talk"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> How they talk

Every pane can list, read and message the others, as MCP tools for Claude, Codex and Antigravity and as the `dojo` command for pi and any shell. Ask in plain words, "send codex-1 a summary of what you changed", or type it:

```
dojo panes                         # who is here, what each is doing
dojo send codex-1 "please review the diff in src/bus.rs"
dojo watch codex-1                 # one line comes here when codex-1 next goes idle, reaches a prompt or exits
dojo read codex-1 60               # the last 60 lines of codex-1's screen
```

Mark one pane as the coordinator (right-click its name) and the others become workers that read only the panes you allow. [Every operation, hook and rule](docs/guide.md#how-harnesses-talk).

The strip below the tabs shows five-hour and weekly balances for all live metered panes. Scroll sideways to see more. Below 15% the amount is highlighted, and a known reset appears beside it. An empty window says **out**. A question mark means the pane did not show a readable figure. The usage balances in `dojo panes` and `dojo state` come from recognized Claude Code, Codex and agy status lines.

<a id="bocka"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> Bocka keeps a shared plan

<p align="center">
  <img src="packaging/readme/plan.png" alt="Bocka in Dojo. The report exports project shows two claims and one hold. The selected item asks who can download reports and offers two answers." width="960">
</p>

You can see who claimed an item, what’s blocking it and which questions need your answer. The Bocka tab and the `bocka` command use the same plan. Each item lives in a small text file in a folder you choose.

**Search a pane** with **Command+F** on macOS or **Ctrl+Shift+F** on Ubuntu. Type text to search the pane’s scrollback. Use the arrows for the previous or next match and Escape to return to the terminal.

**Open a plan** with **Command+B** on macOS or **Alt+B** on Ubuntu. The tab opens the folder selected with `bocka use`. You can also choose a different folder or import a Markdown plan. Return to your panes with **Command+1** or **Alt+1**. To start a new plan from a terminal, run

```sh
bocka init ~/plans/work --name "Work"    # a new plan folder
bocka use ~/plans/work                   # the plan every command and the tab use
bocka where                              # show the active plan
bocka project new M "Manual"
bocka new --parent M --title "Update the guide"
```

Dojo checks for unsaved plan edits before it asks about closing running sessions. Bocka also has a window of its own: the Ubuntu package puts it in the applications menu, and on a Mac `make -C bocka install` installs `XyntetikBocka.app` with the commands.

**Claim and update work.** In a Dojo pane the change log records the pane name. Elsewhere add `--as <name>`. In the new plan above, the first item is M1. Use the ID returned by `ready --claim` and the actual pull request number when you finish.

```sh
bocka prime                        # the session's brief: what changed, its claims, what is ready, the rules
bocka ready --claim                # picks and claims the first ready item in one locked step
bocka show M1
bocka set M1 body+="Added the installation steps."
bocka set M1 status=done evidence=pr:42
```

- **What can be worked on now.** `bocka ready` lists the items nothing blocks, in plan order. `bocka waiting` lists what needs you and what is held.
- **Your priority queue.** Mark the items that matter most, in your order, from the tab or with `bocka prio <ID>`. Ready and each agent's brief show the queue first. Agents can still pick up other ready items.
- **Claims.** Claiming removes the item from the ready list. The default lease is four hours. Use `--ttl` to change it, claim again to renew, or run `bocka release <ID>` to hand the item back. An expired lease stays visible in `bocka active` until someone releases or renews the claim.
- **Questions with the answer first.** An agent asks with `bocka set <ID> owner_decision="Which?" owner_options="Recommended :: why | Other"`. You answer with one click under **Needs you**, and the agent reads your answer from the item.
- **Evidence.** When marking an item done, supply `evidence=` with `pr:<n>`, `commit:<sha>`, `test:<target>`, `file:<path>`, or `none` with a `note=` saying why. `bocka/tools/check-evidence` asks GitHub, through `gh`, whether each `pr:` merged and each `commit:` is on the default branch.
- **Change history.** `bocka changes` lists what others changed since that agent last looked: a hold you removed, a question you answered, an item closed. `bocka prime` opens with the same list.
- **Holds with dates and pictures in the item.** `bocka set <ID> hold="why" hold_until=YYYY-MM-DD` holds an item until a date, and `bocka due` lists it when that date arrives. `bocka attach <ID> <picture> --caption "..."` puts a PNG, JPEG, GIF, HEIC or WebP of up to 10 MB beside the item.
- **Storage.** Keep a local folder or sync it with iCloud Drive or OneDrive. Bocka checks for changes before writing and refuses to open a plan over a mounted network share.
- **One plan, several machines.** From another machine, open the plan by its address, `bocka use ssh://user@host/path/to/plan`, or from the tab. Every change is made on the plan's own machine over your `ssh`, and reads use a checked copy while that machine is away.
- **Reads for scripts.** `list`, `show`, `ready`, `waiting`, `active`, `log`, `search`, `prime`, `due`, `changes` and `prio` take `--json`. `bocka export` writes the open items as Markdown for a reader without Bocka.

**Bocka in Dojo.** Each local pane's label shows the Bocka items it has claimed, and `dojo label` adds a note of your own. A pane on another host can claim, read and update items with `dojo relay` once `~/.dojo/relay` names the absolute path of `bocka-relay` ([the relay](docs/guide.md#the-relay-off-unless-you-set-it-up)). The change log names the pane, and a relayed message is never taken as your approval. When you change an item in the window, Bocka can tell the pane that claimed it, or the pane set with `bocka coordinator <pane>`; that needs [sending from outside Dojo](docs/guide.md#sending-from-outside-dojo-off-unless-you-set-it-up) switched on.

To work on a Bocka item, select it, choose **Start Deshi** and confirm the local checkout. A matching recent checkout is suggested when the item or its project names a repository. The new pane uses normal permission prompts. Its item button takes you back to the original item while that plan is open. The session gets `BOCKA_STORE` and `BOCKA_ITEM`, so `bocka show "$BOCKA_ITEM"` reads the linked item. The linked pane keeps its name for claims and change notices. Starting the pane does not claim the item.

[Bocka's guide](bocka/docs/guide.md) has every command, the JSON fields, plans on other machines and [the file format](bocka/docs/format.md).

<a id="deshi"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> Deshi codes with a local model

Deshi reads code, runs commands and edits files with a model you choose. It runs as a single Rust program and connects to [Xyntetik Runner](https://github.com/Joakimpalm-Zen/xyntetik-runner), vLLM or another OpenAI-compatible server. With Runner, it reports generation speed and prompt reuse. As a session grows, Deshi prunes stale tool output in batches so later turns can reuse the prompt cache.

**Open a Deshi pane** with **+ → Deshi → Open**. Dojo connects it to the server of the role chosen for Deshi under **Runner → Developer/advanced options → Manage server settings**. Over the bus, `dojo_send` sends a message and `dojo_delegate` hands an assignment to another pane and can wait for its report. Picking an Inkling 2 Mini model selects the four-tool profile (read, bash, edit and write) and leaves permissions alone.

**Activity** in a local Deshi pane shows its linked Bocka item, model, permissions and latest turn. For a linked task it shows the status, claim, questions and evidence given in the original plan. A remote plan uses the local copy. Opening Activity makes no SSH connection. Choose **Refresh** to update the view. For a local Deshi shell command, **Review command** shows the command when a complete preview is available. **Allow once** applies to this request only. **Deny** refuses it. **Use terminal** leaves the prompt waiting for your keys. The terminal stays available throughout and handles all other prompts.

**Saved file changes** lists the edits and writes Deshi recorded in this session, including edits you undid. **Show diffs** compares the saved snapshots. Later edits on disk and changes made through shell commands are outside this history.

**Unattended worker** lets Deshi use tools automatically and refuses requests that need a person. It disables **Skip permission prompts** without changing your remembered choice. With Skip alone, Deshi can still ask about incomplete calls. Reconnecting or reopening a saved worker restores its mode, including Unattended. Older saves without the Unattended field load with that option off.

- **Start a new task** with `dojo send worker --new-task <text>` for a Deshi pane named `worker`. Use `-` to read from standard input. If a coordinator is marked, only that pane can start a new task. The bus waits for the worker to go idle and creates a single-use ticket at delivery. Deshi redeems it with its pane token and starts a fresh session. The old session remains resumable. Unused tickets expire when the session changes or the worker exits.
- **Follow up** with a plain send or a typed assignment. In the worker pane, Ctrl-Enter on Linux or Cmd-Return on macOS submits your draft immediately. A peer message never grants approval.
- **Summarize between jobs** from the designated coordinator with exactly `dojo send worker /compact`. The worker must be idle with an empty composer. Wait for compaction to finish before sending the next job. This works for idle pi, Claude Code, Codex and agy panes too.
- **Check progress** with `dojo state worker` for the session and any unfinished stop reason, count and limit. Deshi has no usage meter in Dojo.

**In a terminal**, point Deshi at a running model. The default URL comes from `DOJO_RUNNER_URL` and falls back to `http://127.0.0.1:8080/v1`.

```sh
deshi
deshi --url http://127.0.0.1:8000/v1 --model Qwen/Qwen3-30B-A3B   # vLLM or another OpenAI-compatible server
deshi --permission-mode plan --tools read,grep,glob --mode json -p "Audit error handling in src/"
deshi doctor                                           # checks the server and integrations
```

- **Permissions.** `--permission-mode` or `/mode` chooses `plan` (read only), `manual` (asks before edits, shell and MCP tools), `accept-edits`, `auto-review` (the helper model reviews small project edits) or `auto`. `/permissions` keeps allow and deny rules. Pass `--unattended` only for an authorized worker.
- **Sessions.** Conversations are saved as a tree you can resume, branch and fork: `/resume`, `/session pick`, `/tree`, `/fork`. `/undo` reverts the latest turn's file changes. `--no-session` keeps everything in memory.
- **Context.** `/compact` summarizes older context, `/context` shows what fills it and `/stats` shows speed and token use. A reply cut off by its length limit stays out of the history, and Deshi retries once.
- **Settings and tools.** Settings live in `~/.dojo/deshi.json`, and in a project's `.dojo/deshi.json` once you trust it with `/trust`. MCP servers come from `~/.dojo/mcp.json` and a trusted project's `.dojo/mcp.json`. Skills, prompt templates and hooks extend it.
- **Scripts.** `--mode json` streams events as NDJSON and `--mode rpc` takes commands on standard input. `deshi --eval evals/smoke-suite.json --eval-out report.json`, run from `deshi/`, measures task completion, speed and cache reuse on your own model.

`/help` and `deshi --help` list every command and flag. From `deshi/`, `python3 scripts/test.py --all-targets` runs its tests under an empty temporary home, with stand-in Runner and MCP servers and no GPU.

<a id="local-runner-controller"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> Local models with Runner

Open **Runner** in the sidebar to see which model is running and how much memory is free. Pi and Deshi share the Primary model unless you assign one of them to Helper. **New pane** opens terminals.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="packaging/readme/runner-dark.png">
    <img src="packaging/readme/runner.png" alt="Runner shows free RAM, VRAM and disk space. The selected model fits at 65,536 tokens, with an estimated 3 GiB of RAM and 20 GiB of VRAM." width="960">
  </picture>
</p>
<p align="center"><sub>Sample models and simulated readings. The solid segments show current use. The dashed outlines show what the selected model would need.</sub></p>

Opening **Runner** or pressing **Refresh** checks the machine without starting a supervisor or loading a model. If the supervisor is running, the view follows its readings and lists local models and saved profiles. On Apple silicon, look for unified memory. To check the supervisor from a terminal, run `dojo runner status --if-running`. Add `--json` for scripts.

1. Open **On device**. If the controller is stopped, choose **Load local models**. If Runner is missing, **Install Runner…** checks the latest release online. Review the version, size and verification checks before you confirm installation. Once it finishes, choose **Refresh local models**.
2. Select a model, or use **Link existing GGUF…** to create a profile that uses a file in place. If you restored a missing file at its original path, link it again to refresh the list and reuse its profile. The result appears below the button. **Analyze what models fit this machine** checks local files one at a time at Auto.
3. Pick **Context** and review **Estimated load**. **Auto** checks presets from 262,144 down to 4,096 tokens, including the trained limit when below the top preset. It checks again at startup. Choose a fixed number to test a specific size. **Fit details** lists the steps.
4. **Start model** loads the checked profile without changing the default for new panes. Pause the current server first. **Set as default model** is a separate choice. **Start default model** starts that default. Existing panes keep their connection until you reconnect them.

The header shows the server these controls affect, with its loaded context and GPU layer count when reported. **Play** resumes a paused server or starts the default model. **Pause** waits for work to finish and releases memory until you resume. For a shutdown that allows the next request to start the server again, use **Stop server** in **Developer/advanced options**. The controller can stay online with no model loaded.

On Linux, **Enable CUDA where opt-in is required** applies to fit checks and new profiles. Dojo remembers the setting. Runner Control checks the model before applying a supported flag. Runner 1.26 needs an explicit switch for Inkling 2 Mini. Models with automatic CUDA placement, including Qwen4, keep using it either way. Existing profiles keep their settings. To change the default, recheck the model and choose **Set as default model**.

The trained context can exceed Runner’s default limit. When Runner reports a lower limit for Qwen4, **Context** identifies larger fixed sizes as **extended (experimental)**. Selecting one checks that size and saving it uses the same limit at startup. Auto stays within the normal limit. A successful fit estimates memory use. It does not validate answer quality at that length.

For models that Runner places layer by layer, Auto prefers the largest tested context that keeps every layer on the GPU. If none fits, Auto can use the largest split that Runner confirms fits both VRAM and RAM. Running layers on the CPU can slow generation.

Some mixture-of-experts models use **GPU + RAM** by design. Runner can keep frequently used experts in VRAM and other experts in RAM. Dojo checks the two budgets separately and keeps Runner’s cache format. **Disk** shows the size of the model files. The disk meter shows how much more space the download needs. A blank memory tile means Runner did not report an estimate for that pool.

**Launch command** previews the selected model’s server command after a fit check. It includes the executable, model options and any CUDA or extended-context setting Dojo will pass. Runner chooses defaults for omitted flags. The controller fills in `PORT` and `PID` at launch. In Discover, `MODEL_DIR` stands for the download folder until the local check. Auto can choose a different context or cache if available memory changes.

**Runner telemetry** below the command shows what the connected servers are doing, independently of the model selected for a fit check. Watch busy slots, prompt processing, generated tokens and memory, then scroll for recent turns and events. The newest 24 entries can include rates, cache reuse and warnings when Runner reports them. The panel omits prompt text, answers and raw logs. Opening the tab starts no server.

**Discover** browses a bundled catalogue offline. Both tabs support search, **All**, **MoE** and **Dense** filters and sorting by fit, name or size. The catalogue checks disk capacity and screens dense models against memory capacity. A sparse model can stay on the list even when the file exceeds available memory. Use the online check to estimate how much needs to stay in memory. Models can remain visible while memory is in use. For related file sizes from one publisher, use the model menu in **Model setup** to choose a variant.

**Check fit online** reads the selected file headers from Hugging Face. You can also check the filtered list. The check uses your chosen context and CUDA preference. Changing either clears the online results. **Verified fits only** shows files that passed the check. Review the exact files and revision in **Fit details**. **Download** shows the transfer size and requests those files at that revision.

Follow progress under **On device**. You can cancel a transfer or retry a failed one. After the checksum matches, Dojo checks the downloaded file locally if you have kept that selection. A download never starts a model or changes your default.

Use **Open selected model folder** to manage files in your file manager. **Open download cache** opens the current cache when it differs from the selected model’s folder. Stop the model before removing files and choose **Refresh local models** afterwards.

If you set `RUNNER_HF_CACHE`, the model list also includes completed downloads in the default cache. The disk meter and new downloads use the configured folder.

If Dojo reports an older controller after an update, wait for work to finish and stop any servers you no longer need. Run `dojo runner shutdown` in a terminal, then choose **Load local models** or **Refresh local models**. This connects to the updated controller without loading a model.

Open **Developer/advanced options** for profiles, roles, downloads and server management.

On first use, **Start default model** and **Manage server settings** can restore the model and context from the previous local picker if the model is still cached. If Primary is unset, choose **Manage server settings**, then **Inspect cached files** or **Create profile from GGUF**, and **Use for Primary**.

Choose **Manage server settings** to connect to the supervisor or start it. Assign a saved profile or an attached endpoint to Primary or Helper. Choose which role Pi and Deshi use for new panes. **Start** loads the role's model if needed. For a managed server, you can pause when idle, resume, stop or restart it. **Refresh server settings** shows current progress and any panes a pause is waiting for. **Refresh** returns to the status view. Attached servers stay under their original owner's control.

If you keep a local model in `~/.dojo/runner/local`, it takes precedence for Primary, including when Helper uses Primary. **Manage server settings** shows the file, the arguments the controller can display safely, and environment variable names. An invalid override blocks Primary and shows why. A pane already connected to an override keeps its model and the status row labels it **override**.

**Disable local override** parks the file as `local.saved`. **Enable local override** restores it. Both commands preserve existing files and refuse to replace a file at the destination. The same actions are available with `dojo runner override off` and `dojo runner override on`. To start an instance using Primary, use `dojo runner start NAME --role primary`. Starting a named profile directly leaves the override out.

Under **Manage server settings → Manage Runner versions**, review the download size and verification checks before selecting **Install**. Use **Refresh server settings** to see progress or cancel a download. **Check latest** asks GitHub for the current release and caches the result for a day. Every installation checks the release checksum and the binary's reported version. For bundled release records Dojo also compares an independent copy of the expected digest. A newer release without that record has no protection against replacement of both the download and its published checksum.

Choose an installed version, **Use newest** or **Use PATH** for future starts. The default uses the newest installed version and falls back to the program on PATH. An existing server keeps running its current binary.

With none chosen, none installed and none on PATH, the controller uses the Runner an earlier Runner pane kept in `~/.dojo/runner/runner`. It copies the file into its own versions only when its SHA-256 is one this Dojo has built in, and runs only the copy. A link, another user's file or an unknown digest is not run, and **Versions** says why.

The controller is bundled with Dojo. The inference engine and model files are separate. To use a compatible `runner` already on your PATH, run `dojo runner version select path`. Other options are listed by `dojo runner --help`. Commands that manage instances start a per-user supervisor as needed.

Choose **Monitor live usage** under **Manage server settings** to see current requests, memory use, CPU load and GPU readings when available. The coloured part of a memory bar shows the server's share. The darker grey part shows other use. On Apple silicon, Dojo estimates available memory from free and inactive pages. A fit check shows a separate estimate of the memory a profile would need. Missing readings stay blank or say why they are unavailable. Stale readings show their age when known. Leaving the view stops the live feed.

While connected to the local supervisor, the **Runner** sidebar badge shows **Running** even when the model is idle. It counts all serving local Runners managed by Dojo, including those outside the focused pane. An idle model can still hold GPU memory. **Yield GPU** pauses the selected Runner. Check the tab for any others still running.

A compact status row at the bottom of the window tracks the local Runner of the focused pane, or the Primary role when the focused view uses none. It shows the role and model, condition, live memory bar, last decode rate with a bounded trend across recent turns, prompt reuse, busy slots and a managed-only **Yield GPU** or **Resume** button. Narrow windows drop trailing figures from right to left while keeping the role, condition and action; hiding or minimizing the window stops the status feed.

Choose **View loaded settings** beside a managed server to compare the settings requested at launch with what Runner reports. Differences appear first. Editing the saved profile does not change this view. The first request for device and model details may cause Runner to hash the model in the background. A reported digest alone does not verify its source.

**View recent requests** shows a snapshot of the last 60 reported turns for one server. Choose a pane or role to filter the list. **Details** separates time to first output at Runner from the wait seen by the user. It also shows prompt reuse, context limits, reading and decoding rates, draft acceptance and linked events when reported. **Events** lists up to 200 recent signals. A warning from Runner alone does not establish that the harness held the answer. Use **Refresh** to fetch a new snapshot.

**Pi and small contexts.** With Pi 1.7.0’s default compaction settings the Dojo extension needs 40,480 tokens. A model can fit in memory and still have too little context for Pi. If the model supports it, choose a larger context and check the fit again. For a 32,768-token model you can instead set both `compaction.reserveTokens` and `compaction.keepRecentTokens` to 4096 in Pi’s settings. This keeps fewer recent tokens after compaction. Open a new pane after changing the settings.

A local Pi pane using a configured Runner role sends a request ID and timing and usage measurements to Dojo. The controller keeps these in memory. Tool calls can produce several requests during one reply. A turn in this view is one request. Pi 1.7 reports compaction on the following request because it does not expose the summary stream to the extension. Other providers and panes without a Runner role skip this reporting.

To check a Hugging Face model, choose **Manage server settings → Check a Hugging Face model**. Enter `owner/repository` or `owner/repository:TAG` and choose the intended settings. **Check model headers** reads metadata and the first bytes of each part. It estimates the fit on this computer. An estimate can be incomplete, especially for large headers.

Review the revision, files and disk estimate before choosing **Download model**. Use **Refresh server settings** to see progress or cancel. Runner fetches the current files, so the controller checks the revision before download and compares the reported digests with that revision afterwards. A size-only result is unverified. If the selection changed, check again. Partial or rejected files can remain in the cache. Downloading never starts inference.

From the terminal, use `dojo runner fit owner/repository:TAG -c 8192`, then `dojo runner pull owner/repository:TAG --revision REV` with the full revision printed by the fit.

On first use of **Manage server settings**, Dojo looks for the model and context remembered by the previous local picker. If no profiles or roles exist and the cache contains one complete match, Dojo saves it as `previous` and assigns it to Primary. A fixed context is retained. With no valid context the profile uses Runner's default. The original files stay in place. If the model is missing or ambiguous, review the selection before downloading. You can try the import from a terminal with `dojo runner profile import`.

Under **Manage server settings**, select **Create profile from GGUF** and browse to a local GGUF, or pick a complete model under **Inspect cached files**. Enter a profile ID, then set the context, KV cache, slot count and idle unload timer as needed. **Save profile** keeps the settings for the next start. It does not load a model or change any role. Use **Edit** to change the settings of a saved profile. If someone else has saved it meanwhile, cancel and reopen the editor to see their changes.

Choose **More** for GPU layers, CPU experts and memory reserves. **Next** and **Back** take you through adapters, drafting, reasoning, signature verification and request defaults. **Check options** checks the draft against the selected Runner and local model without saving or starting a server. It lists unavailable choices and settings that can only be checked at load time. Request defaults are suggestions for the harness. Check the loaded settings to see what the server actually uses.

To create a profile from a terminal, put this example in `local.json` and replace the path with the absolute path to your GGUF.

```json
{
  "schema": "dojo.runner.profile.v1",
  "profile_id": "local",
  "model": {"path": "/models/example.gguf"}
}
```

```sh
dojo runner profile save local.json
dojo runner profile resolve local
dojo runner start coding --profile local
dojo runner status
dojo runner logs coding --lines 20
dojo runner stop coding
```

Use `dojo runner profile list` to see saved profiles. Check a saved profile with `dojo runner profile options local`. For automatic context, the loaded settings show the size chosen at startup. The model signature line reports Runner’s signature check separately from the file digest. For example, `dojo runner profile set local server.kv=q8` updates the next start. Use `dojo runner profile show local > local.json` before editing the whole file. Keep its revision when saving again. If another client saved first, the controller refuses the older revision. Remove unused profiles with `dojo runner profile delete local`.

### Sharing a local server

Use the controller to assign a profile or attached endpoint to a role. For example, after saving the profile above, run these commands to share it.

```sh
dojo runner role set primary --profile local
dojo runner role default deshi helper
dojo runner role resolve deshi
```

By default both Pi and Deshi use Primary. Helper uses Primary until you give it its own target, for example with `dojo runner role set helper --endpoint NAME`. Use `dojo runner role list` to see the choices. Changing a role leaves existing connections alone.

Resolving a role from the command line can start the selected profile. Clients asking at the same time share one start. When the result includes a `wait` ID, run `dojo runner op ID --wait` and resolve again for the address. An attached endpoint must already be running. The desktop tab displays these settings.

After a role changes, an app-started server stays available to its existing panes. **Manage server settings** lists the panes still using it. Once the last role and pane leave, Dojo waits for a quiet period and for active requests to finish before stopping it. Cancelling that automatic stop keeps the server running under your control.

If two models cannot fit in memory together, choose **Review switch** beside the role of a server started by the app. Review the destination profile and the affected panes, then choose **Switch when they are idle**. You can cancel while waiting or draining. Dojo stops the old server before loading the new one. If the load fails, it tries to restore the previous server. **Refresh server settings** shows the result. After a successful switch, review the open sessions before reconnecting them. From a terminal, use `dojo runner role switch primary --profile NAME`.

When several panes share a role, **Review all** lists the proposed destinations and context limits. Choose **Reconnect all** to move the reviewed sessions one at a time after their turns. Dojo rechecks each destination and leaves a changed session in place. **Stay** cancels the remaining moves.

To move an existing local pane to its new role or address, choose **Manage server settings**, then **Review reconnect** beside that pane. Reviewing can load the selected model. Check the context limit, then choose **Stay** or move the saved session. A move waits for the current turn to finish and requires an empty input and queue. A changed session or target needs a fresh review.

Once you configure roles, opening a local Pi or Deshi pane connects it to the selected server. Dojo waits for the model to load. If the role is paused or unavailable, the pane shows the reason. Resume or repair that role and reopen the pane. A running turn holds a pause even between model requests. Quitting the last window stops the servers the app started. Servers started from a terminal remain under your control.

While a managed server is paused, messages to its panes wait in Dojo. If the pause begins after a paste, Dojo also waits to press Enter. Delivery resumes when the same server accepts requests at the pane's address. If the server moves, reconnect the session first. A lost status connection holds messages until Dojo can check the server again. Attached servers and SSH panes keep their existing delivery behavior.

Without a configured role or local override, Dojo shows how to set up Primary. A remote agent uses the model server already running on its host.

### Checking a local model

Under **Manage server settings**, choose **Inspect cached files** to see file sizes, incomplete downloads and the profiles that use each file. The command `dojo runner models` shows the same inventory. Add `--digests` to read the files and check their digests.

Choose **Estimate profile memory** beside a profile or run `dojo runner fit --profile local`. The selected Runner estimates placement for the local file and its configured context. An incomplete estimate lists what is missing. Neither command downloads a model.

### Pausing an instance

Use `dojo runner pause coding --no-wait` to block new role connections, wait for the instance to go quiet and stop its process. The pause survives a supervisor restart. Check progress with `dojo runner op ID` or cancel the pause with `dojo runner cancel ID` before stopping begins. Use `--now` only if you intend to interrupt active work.

Status shows whether memory release could be measured. Use `dojo runner resume coding` to reload the profile. The controller tries the previous port first. If that port is in use, check the new address before reconnecting. A failed reload leaves the instance paused. If Runner reports insufficient memory, resume stops before loading. Use `dojo runner resume coding --force` to override that memory check. An incomplete estimate does not block a reload.

A normal stop waits for work in progress. To attach an existing local server, use `dojo runner endpoint add URL --name NAME`. The local supervisor keeps its files in `~/.dojo/runner-control`.

<a id="details-and-limits"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> Details and limits

[The guide](docs/guide.md) has the rest, including what Dojo does not do:

- [What each part of the window does](docs/guide.md#what-it-does), the [first run and privacy prompts](docs/guide.md#first-run), and [Runner, local and on a host](docs/guide.md#adding-a-pane)
- [Remote panes and Windows hosts](docs/guide.md#remote-panes)
- [Safety rules in full](docs/guide.md#safety-rules), and [the files Dojo keeps](docs/guide.md#files-it-keeps), including the relay and the record of bus traffic
- [Build, test and the manual checks](docs/guide.md#build-and-run), and [the source files](docs/guide.md#files)
- [What is not built](docs/guide.md#not-built) and [troubleshooting](docs/guide.md#troubleshooting)
- For the plan: [Bocka's guide](bocka/docs/guide.md), with [what Bocka is not](bocka/docs/guide.md#limits), [every command](bocka/docs/guide.md#the-cli) and [troubleshooting](bocka/docs/guide.md#troubleshooting)

<a id="support-the-project"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> Support the project

Xyntetik Dojo is independent, built in Sweden, and **free whilst under development under Apache 2.0**. A contribution funds the hardware and measurement time behind the next thing: one-off, through Stripe, with no tiers and no gated features. [What contributions enable](https://xyntetik.com/support/)

Found a problem? Open an [issue](https://github.com/Joakimpalm-Zen/xyntetik-dojo/issues/new) with the harness and its version, what the pane showed and what you expected; a bus question is best with the output of `dojo panes`.

<a id="license"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> License

[Apache 2.0](LICENSE). Built in Sweden by [Xyntetik](https://xyntetik.com).
