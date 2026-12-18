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
  <a href="https://github.com/Joakimpalm-Zen/xyntetik-runner">Xyntetik Runner</a> ·
  <a href="docs/guide.md">The guide</a> ·
  <a href="docs/guide.md#safety-rules">Safety rules</a>
</p>

<p align="center">
  <img src="packaging/readme/rollcall.png" alt="Six panes: two Claude Code, two Codex and a pi on a local model answer a roll call sent over the bus from the sixth, with Runner serving in the strip along the bottom" width="900">
</p>
<p align="center"><sub>A roll call: one session asks five others to report over the bus, and they do; Runner serves the pi pane's model in the strip at the bottom.</sub></p>

Claude Code, Codex, Antigravity and local models in one window, on your Mac or Ubuntu machine or over SSH,
talking to each other on a bus that runs on that machine. One asks another for a
review, hears when it is done and reads the answer. Mark one as the coordinator
and the others become its workers. You see every message land, and no message
ever answers a prompt for you.

- **Every agent in one window.** Claude Code, Codex, Google's Antigravity CLI and pi side by side in real terminals, on this machine or on a Linux, Mac or Windows host over SSH. Press plus to add one; each pane also has a tab of its own for a close look.
- **They talk, you see it.** `dojo send codex-1 "review the diff"` lands in that terminal as typed input, tagged with who sent it. `dojo watch` tells a pane when another finishes, and `dojo read` shows another pane's screen.
- **You stay in charge.** A message never answers a permission prompt and never sends the text you have half typed. The sender comes from the pane, never from the text, and what one pane reads of another has the keys and passwords it recognises taken out. These rules guard against a confused agent, not a hostile one: every pane runs as you, and a pane that asks before it acts can send work to one that does not ([the limits](docs/guide.md#safety-rules)).
- **It tells you when you are needed.** Each pane shows whether it is working, idle or waiting on you. A prompt or a finished turn in a pane you cannot see raises a notification, and on a Mac counts on the Dock.
- **A local model that fits.** A Runner pane fetches [Xyntetik Runner](https://github.com/Joakimpalm-Zen/xyntetik-runner) and serves the largest model on its roster whose weights fit in half of this machine's memory, or in three quarters of its graphics card's own memory where it has one (or a share you set), for the pi panes.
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

Dojo runs on macOS and on Ubuntu. The steps for [Ubuntu](#install-ubuntu) follow the Mac's.

This repository also contains [Bocka](bocka/README.md) for managing a shared plan and [Deshi](deshi/README.md) for local coding. Both commands build independently. From the repository root, run `swift build --package-path bocka -c release --product bocka` or `cargo build --manifest-path deshi/Cargo.toml --release --locked`. The binaries are `bocka/.build/release/bocka` and `deshi/target/release/deshi`.

The embedded plan and worker require the suite build (0.4.0 or later). Earlier packages contain the desktop alone. For a source build, put the `bocka` and `deshi` commands on your login shell's `PATH`. Install ripgrep for the small worker's `rg` searches. The Ubuntu package recommends it.

Open **Bocka** in the tab strip to work on the plan selected with `bocka use`. You can also choose a plan from that tab. On macOS press **Command+B** for the plan and **Command+1** for the pane grid. On Linux use **Alt+B** and **Alt+1**. Dojo checks for unsaved plan edits before it asks about closing running sessions.

To work on a Bocka item, select it, choose **Start Deshi** and confirm the local checkout. A matching recent checkout is suggested when the item or its project names a repository. The new pane uses normal permission prompts. Its item button takes you back to the original item while that plan is open. The session gets `BOCKA_STORE` and `BOCKA_ITEM`, so `bocka show "$BOCKA_ITEM"` reads the linked item. Starting the pane does not claim it.

Run `make test-all` to test the four components and their interfaces. The offline parity check uses Pi 1.7.0. The suite uses temporary plans and sessions, and a stand-in model server.

### Local Runner controller

The **Runner** tab shows the local supervisor, its instances and any servers you attached for monitoring. Opening the tab or pressing **Refresh** checks status once. Neither action starts a supervisor or loads a model. From a terminal, use `dojo runner status --if-running` for the same check. Add `--json` for scripts.

Choose **Manage** to connect to the supervisor or start it. Assign a saved profile or an attached endpoint to Primary or Helper. Choose which role Pi and Deshi use for new panes. **Start** loads the role's model if needed. For a managed server, you can pause when idle, resume, stop or restart it. **Update controls** shows current progress and any panes a pause is waiting for. **Refresh** returns to the status view. Attached servers stay under their original owner's control.

If you keep a local model in `~/.dojo/runner/local`, it takes precedence for Primary, including when Helper uses Primary. **Manage** shows the file, the arguments the controller can display safely, and environment variable names. An invalid override blocks Primary and shows why. A pane already connected to an override keeps its model and the status row labels it **override**.

**Turn off** parks the file as `local.saved`. **Turn on** restores it. Both commands preserve existing files and refuse to replace a file at the destination. The same actions are available with `dojo runner override off` and `dojo runner override on`. To start an instance using Primary, use `dojo runner start NAME --role primary`. Starting a named profile directly leaves the override out.

Under **Manage → Versions**, review the download size and verification checks before selecting **Install**. Use **Update controls** to see progress or cancel a download. **Check latest** asks GitHub for the current release and caches the result for a day. Every installation checks the release checksum and the binary's reported version. For bundled release records Dojo also compares an independent copy of the expected digest. A newer release without that record has no protection against replacement of both the download and its published checksum.

Choose an installed version, **Use newest** or **Use PATH** for future starts. The default uses the newest installed version and falls back to the program on PATH. An existing server keeps running its current binary.

The controller is bundled with Dojo. The inference engine and model files are separate. To use a compatible `runner` already on your PATH, run `dojo runner version select path`. Other options are listed by `dojo runner --help`. Commands that manage instances start a per-user supervisor as needed.

Choose **Live readings** under **Manage** to see current requests, memory use, CPU load and GPU readings when available. The coloured part of a memory bar shows the server's share. The darker grey part shows other use. On Apple silicon, Dojo estimates available memory from free and inactive pages. A fit check shows a separate estimate of the memory a profile would need. Missing readings stay blank or say why they are unavailable. Stale readings show their age when known. Leaving the view stops the live feed.

While connected to the local supervisor, a compact status row at the bottom of the window tracks the local Runner of the focused pane, or the Primary role when the focused view uses none. It shows the role and model, condition, live memory bar, last decode rate with a bounded trend across recent turns, prompt reuse, busy slots and a managed-only **Yield GPU** or **Resume** button. Narrow windows drop trailing figures from right to left while keeping the role, condition and action; hiding or minimizing the window stops the status feed.

Choose **Loaded settings** beside a managed server to compare the settings requested at launch with what Runner reports. Differences appear first. Editing the saved profile does not change this view. The first request for device and model details may cause Runner to hash the model in the background. A reported digest alone does not verify its source.

**Recent turns** shows a snapshot of the last 60 reported turns for one server. Choose a pane or role to filter the list. **Details** separates time to first output at Runner from the wait seen by the user. It also shows prompt reuse, context limits, reading and decoding rates, draft acceptance and linked events when reported. **Events** lists up to 200 recent signals. A warning from Runner alone does not establish that the harness held the answer. Use **Refresh** to fetch a new snapshot.

**Pi and small contexts.** With Pi 1.7.0’s default compaction settings the Dojo extension needs 40,480 tokens. A model can fit in memory and still have too little context for Pi. If the model supports it, choose a larger context and check the fit again. For a 32,768-token model you can instead set both `compaction.reserveTokens` and `compaction.keepRecentTokens` to 4096 in Pi’s settings. This keeps fewer recent tokens after compaction. Open a new pane after changing the settings.

A local Pi pane using a configured Runner role sends a request ID and timing and usage measurements to Dojo. The controller keeps these in memory. Tool calls can produce several requests during one reply. A turn in this view is one request. Pi 1.7 reports compaction on the following request because it does not expose the summary stream to the extension. Other providers and panes without a Runner role skip this reporting.

To check a Hugging Face model, choose **Manage → Check before download**. Enter `owner/repository` or `owner/repository:TAG` and choose the intended settings. **Check headers** reads metadata and the first bytes of each part. It estimates the fit on this computer. An estimate can be incomplete, especially for large headers.

Review the revision, files and disk estimate before choosing **Download model**. Use **Update controls** to see progress or cancel. Runner fetches the current files, so the controller checks the revision before download and compares the reported digests with that revision afterwards. A size-only result is unverified. If the selection changed, check again. Partial or rejected files can remain in the cache. Downloading never starts inference.

From the terminal, use `dojo runner fit owner/repository:TAG -c 8192`, then `dojo runner pull owner/repository:TAG --revision REV` with the full revision printed by the fit.

On first use of **Manage**, Dojo looks for the model and context remembered by the previous local picker. If no profiles or roles exist and the cache contains one complete match, Dojo saves it as `previous` and assigns it to Primary. A fixed context is retained. With no valid context the profile uses Runner's default. The original files stay in place. If the model is missing or ambiguous, review the selection before downloading. You can try the import from a terminal with `dojo runner profile import`.

Under **Manage**, select **New profile** and browse to a local GGUF, or pick a complete model under **List cached models**. Enter a profile ID, then set the context, KV cache, slot count and idle unload timer as needed. **Save profile** keeps the settings for the next start. It does not load a model or change any role. Use **Edit** to change the settings of a saved profile. If someone else has saved it meanwhile, cancel and reopen the editor to see their changes.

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

#### Sharing a local server

Use the controller to assign a profile or attached endpoint to a role. For example, after saving the profile above, run these commands to share it.

```sh
dojo runner role set primary --profile local
dojo runner role default deshi helper
dojo runner role resolve deshi
```

By default both Pi and Deshi use Primary. Helper uses Primary until you give it its own target, for example with `dojo runner role set helper --endpoint NAME`. Use `dojo runner role list` to see the choices. Changing a role leaves existing connections alone.

Resolving a role from the command line can start the selected profile. Clients asking at the same time share one start. When the result includes a `wait` ID, run `dojo runner op ID --wait` and resolve again for the address. An attached endpoint must already be running. The desktop tab displays these settings.

After a role changes, an app-started server stays available to its existing panes. **Manage** lists the panes still using it. Once the last role and pane leave, Dojo waits for a quiet period and for active requests to finish before stopping it. Cancelling that automatic stop keeps the server running under your control.

If two models cannot fit in memory together, choose **Review switch** beside the role of a server started by the app. Review the destination profile and the affected panes, then choose **Switch when they are idle**. You can cancel while waiting or draining. Dojo stops the old server before loading the new one. If the load fails, it tries to restore the previous server. **Update controls** shows the result. After a successful switch, review the open sessions before reconnecting them. From a terminal, use `dojo runner role switch primary --profile NAME`.

When several panes share a role, **Review all** lists the proposed destinations and context limits. Choose **Reconnect all** to move the reviewed sessions one at a time after their turns. Dojo rechecks each destination and leaves a changed session in place. **Stay** cancels the remaining moves.

To move an existing local pane to its new role or address, choose **Manage**, then **Review reconnect** beside that pane. Reviewing can load the selected model. Check the context limit, then choose **Stay** or move the saved session. A move waits for the current turn to finish and requires an empty input and queue. A changed session or target needs a fresh review.

Once you configure roles, opening a local Pi or Deshi pane connects it to the selected server. Dojo waits for the model to load. If the role is paused or unavailable, the pane shows the reason. Resume or repair that role and reopen the pane. A running turn holds a pause even between model requests. Quitting the last window stops the servers the app started. Servers started from a terminal remain under your control.

While a managed server is paused, messages to its panes wait in Dojo. If the pause begins after a paste, Dojo also waits to press Enter. Delivery resumes when the same server accepts requests at the pane's address. If the server moves, reconnect the session first. A lost status connection holds messages until Dojo can check the server again. Attached servers and SSH panes keep their existing delivery behavior.

With no roles configured, Dojo continues to look for an existing Runner. Panes on SSH hosts always use the Runner on that host.

#### Checking a local model

Under **Manage**, choose **List cached models** to see file sizes, incomplete downloads and the profiles that use each file. The command `dojo runner models` shows the same inventory. Add `--digests` to read the files and check their digests.

Choose **Check fit** beside a profile or run `dojo runner fit --profile local`. The selected Runner estimates placement for the local file and its configured context. An incomplete estimate lists what is missing. Neither command downloads a model.

#### Pausing an instance

Use `dojo runner pause coding --no-wait` to block new role connections, wait for the instance to go quiet and stop its process. The pause survives a supervisor restart. Check progress with `dojo runner op ID` or cancel the pause with `dojo runner cancel ID` before stopping begins. Use `--now` only if you intend to interrupt active work.

Status shows whether memory release could be measured. Use `dojo runner resume coding` to reload the profile. The controller tries the previous port first. If that port is in use, check the new address before reconnecting. A failed reload leaves the instance paused. If Runner reports insufficient memory, resume stops before loading. Use `dojo runner resume coding --force` to override that memory check. An incomplete estimate does not block a reload.

A normal stop waits for work in progress. To attach an existing local server, use `dojo runner endpoint add URL --name NAME`. The local supervisor keeps its files in `~/.dojo/runner-control`. Existing Runner panes, including those on SSH hosts, keep their current setup.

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

Or let the agent you already have do it. Paste this into Claude Code, Codex, Antigravity or pi:

> Install Dojo on this Mac. Check for the Command Line Tools, Rust 1.89 or newer with Cargo, and Python 3.11 or newer. Tell me if anything is missing. Clone https://github.com/Joakimpalm-Zen/xyntetik-dojo.git and run `make install` in it. Then open /Applications/XyntetikDojo.app and tell me what it asked for on first run.

<a id="install-ubuntu"></a>
### Ubuntu

For suite releases the desktop package includes `dojo`, `dojo-runner`, `bocka`, `bocka-relay` and `deshi`. It replaces the standalone Bocka package and keeps Bocka’s window available. Plans and sessions stay in their own directories.

For a machine without a desktop, use the command archive from a [suite release](https://github.com/Joakimpalm-Zen/xyntetik-dojo/releases). Download `xyntetik-dojo-cli_linux_x86_64.tar.gz` and `SHA256SUMS` from the same release. On Ubuntu 24.04 or later on x86_64 with Python 3, run these commands from the download directory.

```sh
grep '  xyntetik-dojo-cli_linux_x86_64.tar.gz$' SHA256SUMS | sha256sum --check - &&
  tar -xzf xyntetik-dojo-cli_linux_x86_64.tar.gz
```

Add the extracted folder's `bin` directory to your PATH. Keep the rest of the folder alongside it. The command archive needs no Swift, Rust or GTK installation. A local model needs a running Runner.

#### Desktop package

One package, for Ubuntu 24.04 or later on x86_64 (built and tested on 26.04, GNOME on Wayland):

```sh
curl -LO https://github.com/Joakimpalm-Zen/xyntetik-dojo/releases/latest/download/xyntetik-dojo_amd64.deb
sudo apt install ./xyntetik-dojo_amd64.deb
```

`apt` brings the libraries it needs (GTK 4 and the VTE terminal). Dojo is then in the applications menu, and `xyntetik-dojo` opens it from a terminal. The same two lines get a newer version, and `sudo apt remove xyntetik-dojo` takes it out; `~/.dojo` stays.

Or build it yourself, which installs into your home folder without root:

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

That puts the app in `~/.local/lib/xyntetik-dojo`, an `xyntetik-dojo` command in `~/.local/bin` and Dojo in the applications menu. It runs with the Swift you built it with, so keep that toolchain. Run `make linux-install` again after a `git pull` to update it, and `sh packaging/linux/install.sh uninstall` to take it out; `~/.dojo` stays.

The same on Ubuntu as on a Mac: the panes, the tabs, the bus and the `dojo` command, renaming and swapping panes, the Runner strip, notifications and the picker. [What differs on Ubuntu](docs/guide.md#ubuntu), the keys among them, and what is not there yet.

### Both

You need macOS 14 or later, or Ubuntu as above; `python3` on every host that runs a harness; and the harness commands you use on your login shell's PATH. Build [Deshi](deshi/README.md) for local coding with Runner. Claude, Codex, and Antigravity need their own sign-ins. The first run copies a few small tools to `~/.dojo`, adds Codex's bus entry to `~/.codex/config.toml` once if you have Codex, and installs Dojo's agy plugin (the bus and its state hooks) if you have agy. [What it asks for, and why](docs/guide.md#first-run).

<a id="adding-a-pane"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> Add a pane

<p align="center">
  <img src="packaging/readme/picker.png" alt="The picker: Claude, Codex, pi and Antigravity with host, folder and name and an Open button, the Skip permission prompts box with what it does; under them the local model card with Runner's state and a Start Runner button" width="540">
</p>

Press plus, pick Claude, Codex, pi, Antigravity or Deshi, and press Open. Fill in a host to run it on another machine, a folder to start in, or a name if `claude-1` is not it. A pane keeps its harness's own permission prompts unless you tick **Skip permission prompts**, and the picker remembers that per agent. With no roles configured, use the Runner card below to start a local model for Pi and Deshi.

<a id="how-harnesses-talk"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> How they talk

Every pane can list, read and message the others, as MCP tools for Claude, Codex and Antigravity and as the `dojo` command for pi and any shell. Ask in plain words, "send codex-1 a summary of what you changed", or type it:

```
dojo panes                         # who is here, what each is doing
dojo send codex-1 "please review the diff in src/bus.rs"
dojo watch codex-1                 # one line comes here when codex-1 next goes idle, reaches a prompt or exits
dojo read codex-1 60               # the last 60 lines of codex-1's screen
```

<p align="center">
  <img src="packaging/readme/window.png" alt="Three panes in one window: Claude Code coordinates, Codex reviews a function and Antigravity runs the tests; the review and the typed report land in the coordinator's pane as [from: name] lines" width="900">
</p>

Mark one pane as the coordinator (right-click its name) and the others become workers that read only the panes you allow. [Every operation, hook and rule](docs/guide.md#how-harnesses-talk).

<a id="details-and-limits"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> Details and limits

[The guide](docs/guide.md) has the rest, including what Dojo does not do:

- [What each part of the window does](docs/guide.md#what-it-does), the [first run and privacy prompts](docs/guide.md#first-run), and [Runner, local and on a host](docs/guide.md#adding-a-pane)
- [Remote panes and Windows hosts](docs/guide.md#remote-panes)
- [Safety rules in full](docs/guide.md#safety-rules), and [the files Dojo keeps](docs/guide.md#files-it-keeps), including the relay and the record of bus traffic
- [Build, test and the manual checks](docs/guide.md#build-and-run), and [the source files](docs/guide.md#files)
- [What is not built](docs/guide.md#not-built) and [troubleshooting](docs/guide.md#troubleshooting)

<a id="support-the-project"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> Support the project

Xyntetik Dojo is independent, built in Sweden, and **free whilst under development under Apache 2.0**. A contribution funds the hardware and measurement time behind the next thing: one-off, through Stripe, with no tiers and no gated features. [What contributions enable](https://xyntetik.com/support/)

Found a problem? Open an [issue](https://github.com/Joakimpalm-Zen/xyntetik-dojo/issues/new) with the harness and its version, what the pane showed and what you expected; a bus question is best with the output of `dojo panes`.

<a id="license"></a>
## <img src="packaging/readme/section.svg" width="8" height="24" alt=""> License

[Apache 2.0](LICENSE). Built in Sweden by [Xyntetik](https://xyntetik.com).

### Deshi workers

**Unattended worker** lets Deshi use tools automatically and refuses requests that need a person. It disables **Skip permission prompts** without changing your remembered choice. With Skip alone, Deshi can still ask about incomplete calls. Picking an Inkling 2 Mini model selects the four-tool profile and leaves permissions alone.

Reconnecting or reopening a saved worker restores its mode, including Unattended. Older saves without the Unattended field load with that option off.

- **Start a new task** with `dojo send worker --new-task <text>` for a Deshi pane named `worker`. Use `-` to read from standard input. If a coordinator is marked, only that pane can start a new task. The bus waits for the worker to go idle and creates a single-use ticket at delivery. Deshi redeems it with its pane token and starts a fresh session. Unused tickets expire when the session changes or the worker exits.
- **Follow up** with a plain send or a typed assignment. In the worker pane, Ctrl-Enter on Linux or Cmd-Return on macOS submits your draft immediately. A peer message never grants approval.
- **Summarize between jobs** from the designated coordinator with exactly `dojo send worker /compact`. The worker must be idle with an empty composer. Wait for compaction to finish before sending the next job.
- **Check progress** with `dojo state worker` for the session and any unfinished stop reason, count and limit. Local pane labels show open Bocka claims and an optional note. The strip below the tabs shows five-hour and weekly balances for all live metered panes. Scroll sideways to see more. Below 15% the amount is highlighted, and a known reset appears beside it. An empty window says **out**. A question mark means the pane did not show a readable figure. The usage balances in `dojo panes` and `dojo state` come from recognized Claude Code, Codex and agy status lines. Deshi has no such meter in Dojo.
