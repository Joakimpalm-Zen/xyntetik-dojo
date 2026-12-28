# Xyntetik Dojo: the guide

Everything the [README](../README.md) leaves out: what each part of the window does, how panes start, local and remote, how the harnesses talk and the rules the bus keeps, the files Dojo writes, how to build and test it, what is not built, and what to do when something goes wrong.

**Contents:** [What it does, in detail](#what-it-does) · [Requirements](#requirements) · [First run](#first-run) · [Adding a pane](#adding-a-pane) · [Remote panes](#remote-panes) · [How harnesses talk](#how-harnesses-talk) · [Safety rules](#safety-rules) · [Files it keeps](#files-it-keeps) · [Build and test](#build-and-run) · [Not built](#not-built) · [Source files](#files) · [Troubleshooting](#troubleshooting)

<a id="what-it-does"></a>
## What it does

- One window with a grid of terminals. Choose **New pane** (Cmd-T on Mac) and pick Claude, Codex, pi, Deshi or Antigravity (Google's `agy`). An optional host makes it remote (a Linux, Mac or Windows box over ssh). An optional folder is where the session starts (a repo root, a book folder); empty means your home folder. Hosts and folders you used before are one click away. An optional name replaces `claude-1`, `codex-1`, `pi-1`, `deshi-1`, `agy-1`; double-click a name in a pane header (or right-click it) to rename the pane later. Drag a pane's header onto another pane and the two swap places. Drop a file or folder from the Finder onto a pane and its path lands in the composer, quoted for the shell, as in Terminal.app. A row of tabs sits above the panes: All is the grid of every pane, and each pane has a tab of its own that fills the window, so the overview and a close look are one click apart. Cmd-1 is All, Cmd-2 to Cmd-9 the first eight panes in order, Cmd-Shift-[ and Cmd-Shift-] step through them. The harness keeps its token, so its messages carry the new name and others reach it by the new name from then on; it was told its old name at launch, so it may still introduce itself by that.
- The sidebar switches between Panes, Runner and Bocka. Click the expand button in a terminal header to focus it. Click again or choose All to return to the grid. The usage strip stays visible in each view.
- Choose **Theme** at the bottom of the sidebar for **Match system**, **Light** or **Dark**. Dojo remembers the choice in `~/.dojo/appearance` and follows desktop changes in Match system. A theme change updates the terminal palette and the background behind user messages. Programs can still draw their own colours. A new Claude Code session starts with the current light or dark setting, locally or over SSH. The host’s saved preference stays intact.
- Each pane is a real terminal (SwiftTerm and a pty the pane runs itself, so every byte from the harness passes the pane on its way to the screen). The harness sees an ordinary terminal.
- Panes draw on the GPU (SwiftTerm's Metal renderer), so a harness repainting its whole screen keeps up with a plain terminal.
- After a restart the window offers the saved panes: kind, host, folder, name and ask-first, each resuming its conversation when the harness reported a session. On Linux, if a local Codex pane has no saved ID after you use `/resume`, Dojo checks for one session file open for appending by that pane’s Codex process at quit. It reads only the file name and process metadata. If more than one session matches, Dojo leaves the ID unset. A pane with no session reopens fresh, and its header says "started fresh" for as long as it is open. So do remote pi panes, and a local pi too old for `--session-id`: they start as they always have. Nothing reopens by itself. Panes you closed by hand are not in the list. **Reopen** retries the saved panes that have not opened; a failed pane stays offered even while other panes are open and across another restart. **Dismiss** removes the unopened saved panes. Their names stay reserved until they reopen or are dismissed. The list is `~/.dojo/panes.json`, readable only by you; it holds no tokens.
- The terminals use SF Mono Regular at 10.5 points with font smoothing and 15 points between rows. The owner picked it from a sheet of seven standard fonts, each drawn by the app off screen with and without smoothing; change it only from a new sheet of real renders. The half point makes a letter fill its cell: cells snap to whole pixels, and at 11 points every letter would stand about 3% apart on a Retina screen. Cmd-plus, Cmd-minus and Cmd-0 change every pane's text size while the app runs (8 to 24 points); the size is not kept between launches.
- Each pane header shows the name, kind, host, model, queued messages and the state as a mark, also on the tabs: a grey dashed ring starting, a blue triangle running, a green dot idle, an exclamation mark on an orange disc at a prompt, a red ring exited. The pointer on a mark names the state. The pane with the keys has a lighter header with a teal line along its foot, like the selected tab; closing it hands the keys to the pane in its place. A pane at a prompt has a coral ring, and the All tab counts the panes waiting. A turn that finished stays marked on its tab and header until you view the pane: with the app in front, the pane has the keys, so in the grid that takes a click. A prompt or a finish in a pane you cannot see also sends a Mac notification, which opens that pane, and the Dock badge counts what you have not viewed. These come from harness hooks only, once per event, and macOS asks your permission for the notifications and the badge the first time. The panes without the keys sit one step darker, with the bands in them.
- The app runs a bus on `127.0.0.1:7788`. Every harness in the window can call its operations: `panes`, `send`, `read`, `state`, `watch` and `label`.

<a id="requirements"></a>
## Requirements

- macOS 14 or later. Built and tested on macOS 27 (Apple Silicon) with the Swift 6.4 Command Line Tools.
- Or Ubuntu: built and tested on Ubuntu 26.04 (GNOME on Wayland, x86_64) with Swift 6.4, GTK 4.22 and VTE 0.84. See [Ubuntu](#ubuntu) for what it needs and what differs.
- `python3` on every host that runs a harness (the bus shim uses only the standard library).
- `claude`, `codex`, `agy` and `pi` on your login shell's PATH, each already logged in.
- For Pi and Deshi: [Xyntetik Runner](https://github.com/Joakimpalm-Zen/xyntetik-runner). On this computer the Runner tab installs it and starts the model set up for Primary, through Dojo's Runner controller (see [the README's Runner section](../README.md#local-runner-controller)).

<a id="first-run"></a>
## First run

On start the app:

1. Copies `tools/dojo-mcp.py` and `tools/dojo-pi.ts` to `~/.dojo/` and links `~/.dojo/bin/dojo`.
2. If `~/.codex` exists and `~/.codex/config.toml` has no `[mcp_servers.dojo]`, appends the block in `tools/snippets/codex-config.toml`: the dojo MCP server and six state hooks. It does this once and never edits the file again. Delete the block by hand to remove it.
3. If `~/.gemini` exists and agy is on the PATH or in `~/.local/bin`, writes Dojo's agy plugin to `~/.dojo/agy/dojo` and runs `agy plugin install` on it, at every start, so the installed copy follows the app. The plugin holds the dojo MCP server and the state hooks (SessionStart, PreInvocation, the question tool's PreToolUse, PostToolUse, Stop), all running `dojo hook agy`; agy copies it to `~/.gemini/config/plugins/dojo`. agy keeps your choice when you switch it off (`agy plugin disable dojo`); `agy plugin uninstall dojo` removes it. agy takes no hooks or MCP servers on its command line, so a plugin is the way in. Outside a Dojo pane the hooks do nothing and the server lists no tools.

**From Harness Supervisor.** If you ran this app under its earlier name, the first run moves `~/.xhs` to `~/.dojo` (merging folder by folder if `~/.dojo` already exists, keeping any file both have on the new side and saying so) and replaces the `xhs` block in `~/.codex/config.toml` with the `dojo` one, keeping the file as it was beside it as `config.toml.before-dojo`. On an ssh host, run `make remote-setup HOST=...` again.

- **Privacy prompts.** When a harness in a pane reads your Desktop, Documents or Downloads, macOS asks whether the app may, as it does for any terminal app; the first remote pane asks for the local network. With the ad hoc signature `make app` uses by default, every rebuild is a new app to macOS and the questions come back. Run `make cert` once: it makes a self-signed "Xyntetik Dojo" certificate in your login keychain (macOS asks for your password to trust it), and from then on `make app` signs with it and macOS remembers your answers. Or give the app Full Disk Access under System Settings, Privacy & Security, which ends the folder questions altogether.

What needs you, once:

- **Permission prompts, unless you switch them off.** A pane keeps its harness's own permission prompts: Claude asks before it runs a command or edits a file, Codex keeps its approvals and its sandbox, and agy keeps its own (in its Auto mode a reviewer lets safe commands run and asks about the rest). agy's Auto mode, its default, also runs shell commands in its terminal sandbox, which keeps them out of your home folder and `~/Library/Application Support`, so a build that writes there can fail; ticked, agy runs them outside it, as it does commands you approve in its Default mode. The bus sees a prompt and holds messages for the pane while it waits. The picker's **Skip permission prompts** box, unticked on a fresh install, runs Claude and agy with `--dangerously-skip-permissions` and Codex with `--yolo` (no approvals, no sandbox). The harness in that pane can then do anything your user can, so keep it to work you would approve anyway. The picker remembers the box for each agent: if that is how you work, tick it once. A pane opened with it says "unrestricted" in its header. pi has no permission prompts of its own, it runs its tools without asking, so a pi pane always says "unrestricted". Panes saved before this box existed reopen the way they ran. A Codex pane also runs with `--dangerously-bypass-hook-trust` either way: that trusts the six dojo state hooks without a `/hooks` confirmation, and lets the model do nothing more.
- **Startup dialogs.** Claude, Codex and agy may show their own first-run dialogs in the pane (folder trust, browser tools, an update offer). Answer them there. agy asks to trust each new folder, and keeps your answer in its own settings. A pane turns `idle` when its harness reports that its session started.
- Codex shows two startup warnings: command-line config overrides run it without the shared background server (the app passes the peer rule with `-c developer_instructions`), and `--dangerously-bypass-hook-trust` is on. Both are expected.

<a id="adding-a-pane"></a>
## Adding a pane

<p align="center">
  <img src="../packaging/readme/picker.png" alt="The New terminal sheet: Claude, Codex, pi, Antigravity and Deshi with host, folder and name, the Skip permission prompts box with what it does, and the Open button" width="540">
</p>

Choose **New pane**, pick Claude, Codex, pi, Deshi or Antigravity, fill in the host, folder and name as you like and press Open (or Return). Tick "Skip permission prompts" for a pane that should act without asking; unticked, the harness asks first (see "What needs you, once" above). The box comes back the way you last left it for that agent. The sheet only opens terminals: for Pi and Deshi it says in one line which Runner the pane will use, and Runner itself starts from the Runner tab. Leave the host empty for this computer. A pane starts in the folder you give (type it, press Choose, or pick a recent one from the clock at the field's edge), or in your home directory. With a host set, the folder is on that host, typed as it is there; Choose and the recent folders are this Mac's, so they step aside. It runs in your login shell (`$SHELL -l -i`), so PATH is the one your terminal has. A pane never inherits `CLAUDE*` variables from the process that opened the app (so `make run` from inside a Claude Code session does not make the pane's Claude a child session). Close a pane with its x button; that ends the harness.

A local Pi or Deshi pane uses the Runner role set up in the Runner tab, Primary unless you chose Helper for it, and starts that role's model when nothing serves it yet. The header names the role and the model. If a role is missing, Dojo explains how to set up Primary. The Runner tab manages local servers only. Saved Runner panes from earlier versions are skipped.

Open [Runner](../README.md#local-runner-controller) to check free memory and see which local models fit. **On device** lists local models. If needed, choose **Load local models** to connect and **Install Runner…** to review a release. **Link existing GGUF…** uses a local file in place. Pick a model and use **Context** to choose Auto or a fixed size. **Fit details** gives the estimate behind the preview. **Start model** loads a checked model independently. **Set as default model** sets the choice for new panes. **Start default model** starts it. Open **Developer/advanced options** for the full list of actions.

**Play** starts or resumes the model. **Pause** releases memory after active requests finish and keeps the model paused until you resume. **Stop server** in **Developer/advanced options** allows a later request to start the model again.

On Linux, **Enable CUDA where opt-in is required** applies to fit checks and new profiles for models that need the switch. Dojo remembers the setting. Models that use CUDA automatically keep doing so.

Use **Fit details** to compare the estimated load with the memory available at the time of the check. **GPU + RAM** means Runner keeps some experts in system memory. The model file stays on disk. Free disk space cannot cover a shortfall in RAM or VRAM. After freeing memory, run the check again.

For models that split by layer, Auto prefers keeping all layers on the GPU. If no preset allows that, it can choose a slower split when Runner confirms both memory budgets. A model’s trained context can exceed Runner’s default limit. For Qwen4, choose a fixed size marked **extended (experimental)** to try a longer window. The estimate checks available memory. Quality at that length may vary.

Choose **Discover** to search the catalogue offline. Select a file size and context, then **Check fit online**. Review the estimate, revision and files before choosing **Download**. Follow progress and verification under **On device**. Use **Open selected model folder** or **Open download cache** to manage disk space, then **Refresh local models**.

While connected, the sidebar shows **Running** for a local model that is still serving, even when it has no requests. Use **Yield GPU** in the status bar to pause the selected instance. See [local models with Runner](../README.md#local-runner-controller).

### Following a Bocka task in Deshi

1. In Bocka, select an item and choose **Start Deshi**. Confirm the local checkout. If a pane is already linked to that item in that plan, Dojo takes you there. For a saved pane, choose **Reopen** to continue the session. Starting a pane leaves the claim up to the worker.
2. Open **Activity** in the pane header to see the model, permission mode, latest turn and linked item. **Refresh** checks the original plan. For a plan on an SSH host, Activity reads the local copy. Open the plan in Bocka to get a newer copy.
3. When **Review command** appears, read the whole command, scrolling if needed. **Allow once** grants only that call. **Deny** refuses it. **Use terminal** returns you to the unanswered prompt. You can also answer directly in the terminal while the preview is open.
4. Use **Show diffs** to compare the before and after snapshots Deshi saved for its edits and writes. Check the checkout separately for changes made by shell commands. A turn can end with work still open. Check the Bocka status and review the evidence the worker gave.

Command review works for plain shell commands in an interactive local Deshi pane. The card shows the line count. Commands with blank lines, more than four lines or hidden formatting go to the terminal for review. Multiline commands can be approved only once at the prompt. Dojo and Deshi check each other's process identity over a private connection. Closing the preview alone gives no answer. A message on the bus cannot approve a command. For other tools, incomplete previews or older Deshi versions, answer in the terminal.

<a id="remote-panes"></a>
## Remote panes

Set up a host once, with one command from this repository:

```
tar -C tools -cf - dojo-mcp.py dojo-pi.ts | ssh user@box 'mkdir -p ~/.dojo && tar -C ~/.dojo -xf - && python3 ~/.dojo/dojo-mcp.py install'
```

(`make remote-setup HOST=user@box` runs the same.) It puts the shim and the pi extension in `~/.dojo` on that host, links `dojo`, and adds the Codex entries and the agy plugin there if Codex or agy is installed. Nothing else runs on the remote host. On this Mac the app puts its own shim in `~/.dojo` at every start, before the bus starts, and runs the rest of `dojo install` once the bus is up; a remote host keeps the one from its last setup, so run it again there after an update: with an older shim, an agy run as a tool in a pane on that host can still report into the pane.

Then choose **New pane** and enter `user@box` as the host (or pick it from the clock at the field's edge once you have used it). The app probes the remote shell, then stages the pane token over standard input on a separate SSH connection without a terminal. The remote launcher reads the private file and removes it. The interactive command looks like this.

```
ssh -t -R <the pane's port>:127.0.0.1:7788 -o ServerAliveInterval=30 -o ServerAliveCountMax=3 user@box '<harness in the remote login shell>'
```

The harness runs in the remote login shell (`$SHELL -l -i`), so it needs to be on the PATH that shell sets. That shell can be sh, bash, zsh, dash, ksh or fish, and so can this Mac's: the command is quoted in a way all of them read alike. A csh or tcsh login shell does not work: it takes no `-l` together with a command. The reverse tunnel lets the shim on the remote host reach the bus at that port of `127.0.0.1` there. Before a Claude, Codex, pi or Antigravity pane starts its harness it asks the bus through that tunnel whether it knows this pane (`dojo panes`, with the pane's own port and token), and starts only on an answer that shows a bus that does: without the tunnel the harness could not report its state, and the bus would never learn of a prompt there. The remote host's own keys, logins and tokens are used; the app stores none. Use key-based SSH; a password prompt shows up in the pane. A remote Pi pane looks for a model server on that host. Start the server there before opening Pi.

### Windows hosts

A Windows host with OpenSSH Server and MSYS2 at `C:\msys64` works the same way. MSYS2 elsewhere (a portable install) is named by `DOJO_MSYS2_BASH`, the full path to its `usr\bin\bash.exe`, in the ssh session's environment: sshd's `SetEnv`, or the user's environment. The probe reads it there. Everything Dojo writes on the host goes under that bash's `$HOME`: Win32-OpenSSH passes the Windows profile (`C:\Users\<you>`) as `HOME` and MSYS2 keeps it, so `~/.dojo` and Runner's files are there unless the host sets `HOME` elsewhere (in an MSYS2 profile script, say). Setup runs `dojo install` with the first of `python` and `python3` that runs, passing over the Microsoft Store stub, which `MSYS2_PATH_TYPE=inherit` can put first on the PATH. The probe sees cmd.exe answer `Windows_NT`, and the pane then runs the same harness command in MSYS2's bash (`bash.exe -l`, with your Windows PATH inherited, so `claude` and `codex` are found where you installed them). The command travels to cmd.exe as base64, so none of its quotes, pipes or percent signs are seen by cmd.exe.

`make remote-setup HOST=user@winbox` detects Windows too. There, `dojo install` writes two small sh scripts in `~/.dojo/bin` instead of a symlink: `dojo`, and a `python3` that runs the Python it was installed with (on Windows, `python3` on PATH is usually the Microsoft Store stub). The harness line puts `~/.dojo/bin` first on PATH, so the MCP shim and hooks find a working `python3`.

Claude Code and Codex both run on a Windows host and reach the bus through the tunnel. agy does not, yet: it runs its hooks and status line with cmd.exe, so `dojo install` installs no plugin there. Codex's config hooks call `python3 "$HOME/.dojo/dojo-mcp.py" hook`, which finds the working `python3` in `~/.dojo/bin`.

Each remote pane has its own forward to the bus, on a free port of its host, so closing one leaves the others connected. A keepalive detects a dropped connection within 90 seconds. When the pane exits, choose **Reopen** in its header to reconnect and resume the conversation. The button appears only for remote agents with a resumable session. Remote pi starts fresh, so use **New pane** for it.

<a id="how-harnesses-talk"></a>
## How harnesses talk

The operations, as MCP tools for Claude, Codex and agy (`mcp__dojo__panes` and so on; `label` is a command only) and as the `dojo` command for pi and any shell in a pane:

```
dojo panes                         # name, kind, host, state, queued, model, usage, label; * marks you
dojo send codex-1 "please review the diff in src/bus.rs"
dojo send codex-1 - <<'EOF'              # quotes, backticks, several lines: on stdin, nothing runs
Two things:
1. `make test` fails on main
2. the diff in src/bus.rs
EOF
dojo read claude-1 60              # last 60 lines of claude-1's screen
dojo state pi-1
dojo watch codex-1                 # one line comes here when codex-1 next goes idle, reaches a prompt or exits
dojo label reviewing               # add a note beside open claims, or omit the text to clear the note
dojo send fable --type report repo=xyntetik-dojo pr=92 head=e07bd8a checks=ci=pass,hygiene=pass mergeable=yes
```

Four kinds of message have a typed form: `assign`, `report`, `merged` and `bug`. The bus checks the fields, refuses a message that is wrong with what is wrong, and types a card the other side reads as plain lines; `dojo audit --type report` lists them later. The fields of each are in [the bus note](bus-capabilities.md#typed-messages-d215).

<p align="center">
  <img src="../packaging/readme/window-dark.png" alt="Sample Dojo grid in dark mode with two running terminals, one idle and one waiting for an answer" width="960">
</p>

`watch` replaces waiting and polling. A pane asks once and gets one `[from: codex-1] Bus notice: codex-1 finished its turn.` line, delivered like any message. The notice says it comes from the bus, since the target did not write it, and it says what it rests on: `finished its turn` when a hook reported that, `looks idle` when the screen has been still for 15 seconds but no hook has reported the end of the turn, which may still be going, and `is idle` for a pane with no hook-reported turn. Any of them ends the request; read the pane or watch again, and a real finish after `looks idle` still reaches you. A target that closes ends the request with a line, and so do 12 hours with no news. Remote hosts need `make remote-setup` once for the new command.

`send` types `[from: <your pane>] <text>` into the target terminal and presses Enter, so the target harness gets it as typed input. Ask any harness to do it in plain words: "send codex-1 a summary of what you changed".

Local pane labels show the open Bocka claims held by the pane’s current name. Dojo reads `bocka active --json` in the background when a local agent pane opens, closes or changes name, and when Bocka signals a change. A check every five minutes catches edits from elsewhere. Without a readable plan, only the note shows. Remote panes keep their own text.

Use `dojo label reviewing` to add a note of up to 40 characters. On local panes, item IDs come from Bocka and are removed from notes. Sending just a list of IDs requests a refresh. Plain `dojo label` clears the note and keeps the claims. The label appears in the header, tab and `dojo panes`. After ten idle minutes it turns coral and shows the idle time.

| Harness | Bus tools | State | Peer rule |
|---|---|---|---|
| Claude Code | `--mcp-config` at launch | hooks via `--settings` at launch: SessionStart and PostModelSwitch as command hooks (`dojo hook`; Claude Code runs no http hooks for SessionStart; PostModelSwitch carries the new model for the header), http hooks for UserPromptSubmit, PermissionRequest, PostToolUse, Stop, Notification (`permission_prompt`, `idle_prompt`, `agent_needs_input`, `elicitation_dialog`) | `--append-system-prompt` |
| Codex | `[mcp_servers.dojo]` in `~/.codex/config.toml` | command hooks in the same file (`dojo hook`): SessionStart, UserPromptSubmit, PermissionRequest, PostToolUse, Stop, Interrupt | `-c developer_instructions` |
| Antigravity (`agy`) | the plugin's `mcp_config.json` (`dojo install`) | the plugin's command hooks (`dojo hook agy`, which reads agy's own JSON): SessionStart, PreInvocation (the first model call of a turn is the prompt, later ones are work going on), PreToolUse of the question tool (`prompt`), PostToolUse, Stop; and the pane's status line, passed with `--settings` for that session only: `dojo statusline agy` reports `prompt` while agy shows a permission dialog and the agent's state otherwise, telling the bus only what changed, and prints one plain line like the Claude panes' (usage, context, model, effort). agy has no hook for a permission dialog, and its status line does not show a question | in `DOJO_PEER_RULE`, which the SessionStart hook hands to agy as a system step; a resumed conversation keeps the one it was given |
| pi | the `dojo` command (pi has no MCP by design; it runs `dojo` with its bash tool). The pane passes `--tools read,bash,edit,write`, so a `defaultTools` setting of yours cannot leave it without bash, and `--tui-mode fullscreen`, so the composer sits at the bottom of the pane whatever your `tuiMode` setting says | the `dojo-pi.ts` extension: session_start, agent_start, agent_settled, ui_prompt_start, ui_prompt_end | `--append-system-prompt` |

An agy pane prints its rows less one as new lines before agy starts (from `stty size` in the pane's own shell, here or on a host; none without a terminal), because agy draws a new session from its cursor down: so its composer and status line stand at the foot of the pane, as the other panes have theirs. agy's full-screen mode was not taken for this: it still draws from the top down, and it takes the mouse, so selecting text would need Option. A message taller than agy's composer shows there by its end, under "↑ N more lines": the bus takes that part of its text, in its place, for the paste. Claude Code does the same with its own words: its composer's top line reads "─── ↑ 3 more ───" over the end of the text, and the bus takes that end for the paste too. A command agy runs in the background has a row of its own under the composer ("● [07:46:48] sleep 75 running") until it ends; the bus types into the composer above those rows as into any other. Only the pane's own agy reports to the bus: its launch line sets `DOJO_HARNESS=agy` and puts the pid of that agy in `DOJO_AGY_PID`, and Dojo's plugin acts only when the agy that runs it has that pid. So an agy run as a tool inside a Claude or Codex pane, which inherits that pane's token, moves nothing there, nor does an agy that the agy pane's own agent runs (`agy -p`), which inherits the whole pane; and the bus refuses agy's events from a pane of another kind.

The pi extension also registers Runner as pi's `runner` provider. It observes the editor submission callback to report prompts, built-in commands and shell lines; accepting autocomplete does not release the hold. It tells pi the context the server runs at: Runner's `context_window` from its model list, or for llama.cpp the `n_ctx` on `/props`, then the model's trained context, then 32k; the output limit is a quarter of that, up to 16k. Without this a 262k server was treated as 32k and pi compacted itself until it stuck.

### Compact a local model between jobs

`dojo panes` and `dojo state` show the five-hour and weekly balances and reset times available in a recognized Claude Code, Codex or agy footer. A custom status line may show no usage. Context remaining is separate. Reset times use the harness's clock.

When the pane shows zero usage or a recognized limit refusal, `dojo send` tells the sender what the pane shows. A depleted window with a printed reset holds delivery until that time or an earlier recovery. The hold expires even if the screen stays unchanged. Without a reset the normal delivery rules apply immediately. Local panes interpret clock times without a zone using Dojo’s local time. A remote clock time without a zone cannot hold delivery. A positive remainder below one percent still allows delivery. The coordinator gets one warning when a worker falls below 10%, rearmed after recovery.

The designated coordinator can send exactly `dojo send worker /compact` to an idle pi, Deshi, Claude Code, Codex or agy pane named `worker`. This asks the harness to summarize its context. The bus passes the command alone, records the action and refuses a busy pane or an unsent draft. Wait for the harness to finish before sending the next job. Other text, including slash commands with arguments, keeps the sender label.

<a id="safety-rules"></a>
## Safety rules

- **A relayed message never answers a prompt.** The bus types into a pane that is `idle` or `running`; a busy harness keeps the input in its own queue and reads it when its current step ends, sooner than the end of its turn. A pane at a permission prompt or question dialog (`prompt`) or not yet started (`starting`) gets the message queued. The bus also looks at the screen, in the same step as each write. Before it types into a Claude, Codex or agy pane it wants to see that harness's composer as the last thing on the screen: the lowest row that starts with the composer's mark, one row long, closed off as that harness closes it (Claude and agy between two ruled lines, Codex after an empty row), with nothing under it but a few status and hint rows (set in, but for agy's status line, which starts in the first column). agy's rule was read off agy 1.5.9 in a terminal; its dialogs, its question and its slash-command menu take the composer's place. A row that reads as a numbered choice, a frame, or a dialog's key hints ("enter select", "esc to cancel") under it means a dialog, and the message waits. Before it presses Enter it wants to see its own text in that composer, or the harness's stand-in for a long paste (one that was not there when it typed; a composer that already shows a stand-in is not typed into): an Enter never goes to a screen the text did not reach. It also wants the rows under the composer to be the ones it saw when it typed. A status line whose numbers moved on is the same row, and so is a hint row that lost whole parts, or the harness's own hint for a paste; a row that is new, or that gained anything, is taken for a dialog that opened under the composer, and the Enter waits. The rows are matched one for one, so a row more than before always waits. A row that changed in place and then reads the same for three seconds, with no sign of a dialog in it, becomes the row to compare against, so a status line that changed a word does not hold a message for good. A pager or an editor opened in the pane shows in the terminal's other screen buffer: the bus learns the harness's buffer when a turn ends or a prompt is sent with a composer on the screen, and types nothing while the other one shows. If you press Enter in the pane between the bus's text and its Enter, that counts as sending the text only when the composer is empty or shows the harness's own row for a queued message, or a hook after your Enter reports a prompt with that text. If the composer then holds the bus's text in a changed form (a completion or your own keys edited it; eight characters in a row of it are still there), that is your draft whatever a hook said, and nothing is typed onto it; other text there is your draft too unless such a hook came, since the harness writes suggestions of its own into an empty composer; if it still holds the bus's text, the bus's Enter comes once you are quiet. So a dialog whose hook was lost holds the message, as does a model picker, a menu, or any other screen that covers the composer; the header says "queued, no composer on screen", or "Enter held, message not in a free composer" when the text is already typed, and so does a composer drawn in a way this version does not know. When the rule cannot tell, it holds: a held message is in the header for you to act on, and a keystroke in a dialog is not. A status row with a folder in it whose name holds two spaces or a middle dot and then a dialog's key words (`~/project  press enter`) holds the pane. Two things are left. One is a dialog that is up before the bus types, reports no hook, and is drawn as a composer is, down to the plain rows under it: nothing on the screen tells the two apart. The other is the moment between the look and the keystroke reaching the harness, which the bus cannot close: a dialog the harness draws in that moment is not seen. Measured on a Mac, a key written to a pane is back on its screen in about 6 milliseconds (11 at the slowest of 60); for a pane on a host it is the connection's round trip. A pi pane has no dialogs and is typed into as before. Whatever has queued goes out as one input, each message on its own line, the moment the pane can take it.
- **Your unsent text is never sent for you.** The bus holds a pane's queue while you have typed into it in the last 3 seconds and while text may be unsent in its composer (the header says "unsent text here"). A terminal cannot tell the app that a composer is empty: Backspace at the start of a line deletes nothing, undo and yank bring text back, a tab becomes spaces. So the hold is one-sided: any key that can put text in the composer turns it on (a character, a paste, a prompt recalled with Up or Down, an editing chord), and it turns off only when the harness itself reports your prompt submitted (its UserPromptSubmit hook; Enter alone is not proof, it can accept a completion and leave the text where it was) or when Ctrl-C empties the composer; deleting and moving change nothing. A stale hold after a character typed and deleted ends with one Ctrl-C. A submission hook that arrives after you started typing the next prompt is for the earlier one and leaves the hold on. In Claude Code, Codex and agy the bus reads the composer too: once you have been quiet, a composer that shows empty in its own frame (its mark in the first column, between its ruled lines, or after an empty row in Codex) ends the hold, and a submission hook ends it only when the composer shows empty or still shows the prompt the hook names, since the hook can be for a message the harness had queued. While a pager or an editor shows in the other screen, the composer is not read. If you erase or edit a relayed message before its Enter, the bus reads what is left once you are quiet: an empty composer drops the Enter, an edited message is your draft and holds the queue. In pi, a slash command or a `!` shell line empties the editor without a model turn; the extension reports those too. In a shell pane, which has no hooks, Enter is the submission. The Enter that follows a relayed message is pressed a moment after the text, and not at all if a prompt opened or you typed in that moment. A line inside a message that starts like a `[from: ...]` tag is set in by a space, so only the bus writes a line that begins with one. Keys in the kitty keyboard protocol are read the same way, and the terminal's own answers to the harness (cursor position, colours) count as nobody typing.
- Claude Code can show a dim suggestion in an empty composer. Dojo checks the cursor and the style of the full suggestion in the framed input. A typed prefix still holds the queue.
- **A fresh Codex pane is ready without a hello.** Codex sends SessionStart with the first prompt, not at startup, so the bus treats a `starting` Codex pane as idle once its screen shows the composer ("Ask Codex to do anything") and has been still for 3 seconds. A Codex startup dialog covers the composer, so the bus does not type into one. Claude and pi announce their start themselves, and an agy pane's status line reports `idle` as soon as agy is ready (agy, like Codex, reports its session start with the first prompt).
- **A lost Stop does not hold messages forever.** A turn can end without a Stop hook (Codex at its usage limit did). A `running` pane whose screen has not changed for 15 seconds is idle again; every harness animates a spinner while it works. A pane at a `prompt` is never timed out.
- **No App Nap mid-work.** Dojo keeps App Nap off while any pane is open so background retries stay on time, and disables idle system sleep while any pane is `running` (display sleep stays on the Mac's own schedule); both end when panes close or go idle.
- **No frames while the screen is off (Linux).** While the screen is off or its shield is up, the window paints nothing; the panes, their programs and the bus run on, and the window paints again when the screen comes back. GNOME's compositor keeps the feedback of each frame a window draws while the screen is off and sends all of it at once when the screen comes back; after a long night of frames that once came to more than it allows one window, and it closed Dojo and every pane in it.
- **Every message carries its sender.** The sender is taken from the calling pane's token, not from the message text; a `[from: ...]` tag a harness puts at the front of its own text is dropped, so the tag is never doubled or faked. A later line of a message that could show as beginning with a tag is set in by one space. The test reads the line's start without every character that is not plain ASCII, so nothing invisible, combining or dropped by the terminal, in front of the tag or inside it, hides one; a line such as `é[from: x]` gets a space it did not strictly need. If a later line mixes right-to-left text and a sender tag, Dojo prefixes it with `text: ` to keep the tag from appearing first when the terminal lays out the line. The `[from: <name>]` tag shows in the Xyntetik green wherever a harness paints it: the pane colours it on the way from the harness to the screen.
- **Terminal controls and invisible tags.** The bus removes terminal controls and bidirectional overrides from messages. It also removes Unicode tag characters (U+E0000 through U+E007F) from messages and screen reads because they can carry invisible text. A flag emoji that uses these tags can appear as a plain black flag. The original terminal screen stays unchanged. Where the harness supports bracketed paste, a message arrives as one paste. Otherwise line breaks become spaces.
- **The owner comes first.** The bus holds messages for a pane you typed into in the last 3 seconds.
- **Peer messages are not approval.** Each harness is told at launch that `[from: ...]` lines are messages from other sessions, to weigh as information and never as the owner's approval.
- **Roles, once you mark a coordinator.** Right-click a pane's name and choose Make This the Coordinator. The other agent panes are then workers: they still list the panes, ask a state and send to any pane, but they read only the panes you let them (right-click the worker's name, May Read) and watch only the coordinator. A refused call says why, for example `read of 'codex-2' is not allowed for 'codex-1', a worker pane; ask the coordinator, 'claude-1'`, and goes into the record. The coordinator's header says so, and a worker's says what it may read. Until you enable roles, every pane has full access. Closing the coordinator or failing to reopen it keeps worker limits in place. To turn roles off, choose Stop Being the Coordinator on the current coordinator. If it is gone, first appoint a replacement. Shell panes are yours and never limited. The mark and the grants come back with the panes after a restart.
- **`read` takes secrets out.** What another pane reads of a screen has every live bus token, the outside route's while it is on, replaced by `[dojo token]` (matched exactly, also when the terminal wrapped it across two rows) and known secret shapes replaced by `[redacted: <kind>]`: private key blocks, AWS access keys, GitHub, GitLab, Anthropic, OpenAI, Stripe, Google, npm, SendGrid and Hugging Face keys, Slack tokens and webhooks, JSON web tokens, `Authorization: Bearer` values, passwords inside URLs and after `curl -u`, and `NAME=value`, a YAML `name: value` row or a JSON `"name": "value"` where the name holds TOKEN, SECRET, PASSWORD or API_KEY. A quoted value is taken to its closing quote. A secret of any of these shapes that the terminal wrapped onto the next row is taken out whole, where the row reached the pane's width: by the terminal's own count of the cells it uses, or by its characters where they are more, as for a row the terminal kept past the right edge when the pane narrowed. The terminal counts cells only up to the width, so that part past the edge counts by its characters, a wide character as one. A type on a row of its own (`token: String,`, `password: string;`, `secret: Data`) is code and stays, and so does a value that is exactly such a word. Rows keep their place, and the reply says how many were taken out (`dojo read` on stderr). It is always on. Your own view of a pane is never changed. A pattern list misses things, so this is a backstop, not a reason to leave secrets on screen.
- **A record of the traffic.** Every bus operation is a line in `~/.dojo/audit`, chained by hash and kept 30 days; see [the record](#the-record-of-bus-traffic), and there what the chain shows and what it does not.
- **Local and token-checked.** The bus listens on the loopback interface only. Each pane gets a random token for this run of the app; every bus request needs one. A pane on this Mac gets its token in its environment. A remote pane's token travels in the ssh command, so while the pane runs it can be read from the process list, on this Mac and for a moment on the host, by anyone who can list your processes there.
- The app stores none of your keys, tokens or SSH credentials. Two things of its own are on disk: `~/.dojo/outside-token` while the outside route is switched on, and the record, which keeps the text of each send with the secrets it recognises taken out.
- **What these rules do not do.** They guard against a confused agent, not a hostile one. Every pane runs as you, so a harness can do with its own tools whatever you can: read the record and the other harnesses' transcripts on disk, or another pane's files. A pane that keeps its permission prompts can send work to a pane that skips them, and a pi pane always skips them, so a message can lead to an action that nobody was asked about; the record shows that it was a message and from whom. Roles limit what a worker reads and watches, not what it sends.

To install the peer rule permanently as well (for sessions started outside the app):

| Snippet | Where it goes |
|---|---|
| `tools/snippets/CLAUDE.md-snippet.md` | `~/.claude/CLAUDE.md` or a project's `CLAUDE.md` |
| `tools/snippets/codex-AGENTS.md-snippet.md` | `~/.codex/AGENTS.md` or a project's `AGENTS.md` |
| `tools/snippets/pi-APPEND_SYSTEM.md` | `~/.pi/agent/APPEND_SYSTEM.md` |

`tools/snippets/claude-settings.json` and `tools/snippets/claude-mcp.json` are exactly what the app passes to Claude at launch (tests keep them equal). You do not need to install them. A by-hand equivalent of the MCP part is `claude mcp add --scope user dojo -- sh -c 'exec python3 "$HOME/.dojo/dojo-mcp.py"'`; the tools only work in a pane, where `DOJO_TOKEN` is set.

<a id="files-it-keeps"></a>
## Files it keeps

`DOJO_PORT` overrides the bus port, `~/.dojo/relay` turns on the relay below, and `~/.dojo/outside` turns on sending from outside Dojo, also below. There is no other setting. Beside the tools the first run copies there, the only files the app keeps in `~/.dojo` are:

- `hosts` and `folders`: the hosts and start folders you used, latest first, one per line;
- `panes.json`: open panes and unopened saved panes offered to reopen, readable only by you, with no tokens. A read grant on a pending pane stays saved until that pane reopens or is dismissed;
- `unrestricted`: the agents whose last pane skipped permission prompts, so the picker's box starts that way;
- `notifications`: what macOS allows the app (alerts, the badge), written at launch and after each request;
- `runner/`: Runner's binary, its roster copy, the 16 MiB model heads, the fits list, your model choice and the local override if you wrote one;
- `audit/`: the record of bus traffic, below;
- `live.json`: the panes for other tools on this Mac to read, readable only by you: name, kind, host, state, since when, and label, with the app's process id so a file left by a crash reads as no Dojo. Never a screen, a message, a session or a token. Written at most once a second while the app runs and removed when it quits. Bocka reads it to show which pane holds which item.
- `outside-token`: only while you have sending from outside switched on, below: the port and a token, readable only by you, new at each launch and removed when the switch goes or the app quits.

Edit or delete any of them by hand.

### The relay, off unless you set it up

A pane on another host can run one program on this Mac: `dojo relay <words...>`. `~/.dojo/relay` holds that program's absolute path, and without that file the bus has no such route and nothing changes. Bocka uses it, so that a remote pane can update the plan.

A pane chooses the words and never the program. The words go to it as arguments, with no shell, and the program gets the pane's name in `RELAY_PANE`, from the bus and never from the pane. It runs with a small environment and no stdin, for 20 seconds at most, one at a time. You must own the config file. You can point it to your own program or to a packaged program owned by root. Neither file may be writable by the group or others. Keep both paths in folders owned by you or root. A group-writable folder must use your private primary group. The system temporary directory may use its sticky bit to protect existing entries. These checks cover symbolic links and their targets. For a root-owned program every folder on the path must also be owned by root and protected from group and other writes, including the paths to a symbolic link and its target. The program decides which words it accepts, so write it as you would anything reachable from another machine. The result goes back to the pane that asked, and like any bus message it is never your approval of anything.

### Sending from outside Dojo, off unless you set it up

A program that is not in a pane, such as Bocka's window telling a pane that you changed its item, can send a line to a pane with `dojo send <pane> <text>`. That is off until you switch it on, because it lets any program running as you type into an agent's pane:

```
touch ~/.dojo/outside && chmod 600 ~/.dojo/outside
```

Within five seconds the app writes `~/.dojo/outside-token`, and `dojo send` run outside a pane uses it. To switch it off, delete `~/.dojo/outside`: the token file goes within five seconds, and `dojo send` outside a pane refuses again. The switch must be a regular file of yours that no one else can write, or it does not count and the window says why.

It only sends, and only free text: a request that carries a typed message's `type` or `fields` is refused. It cannot list the panes, read one, watch one or ask a state. Every line arrives as `[from: outside]`, whatever the program says about itself, so a program says who it is in its own text. A line from outside waits at a permission prompt and behind your unsent text exactly as a pane's message does, at most 30 lines a minute get through, and the record below keeps every use, refused ones too (a caller with a wrong token is recorded as any caller with no valid token is, see below). Like any bus message, it is never your approval of anything.

### The record of bus traffic

A send receipt says whether the message reached the pane input immediately. Follow its `message_id` in the audit to see the rest. A `paste` keeps those messages pending until `deliver` at Enter or a `drop` with a reason, including a pane closing. Each lists its `message_ids`. If a message is dropped the bus tells each sender that is still open why. Dropping a bus notice generates no further notice. An Enter that waits for the terminal to show the paste or for a change below the composer to settle says why in the header and the audit. The queue lives in the running app.

The app writes one line per bus operation to `~/.dojo/audit/<date>.jsonl` (UTC days), readable only by you: the time, the operation, which pane asked, the pane it was about, and the outcome (delivered, queued, or refused and why). A `send` keeps its text, with secrets taken out as in `read`; the pane it went to got the text as sent. A `read` keeps who read whom, how many lines and how many secrets were taken out, never the screen. The record also has each delivery with its senders and whether the target keeps its permission prompts, what became of the Enter after it (sent, owed until a prompt closes or your keys stop, or dropped because you typed into that composer), each Enter you press in a pane (no content), each change of a pane's state, and whether your keys came in between when a pane leaves a permission prompt. So for anything a pane did, the record shows what came just before it: your keys, or a message and from whom.

A request with no valid token can come from any program on this Mac, so the record takes little from it: the operation only if it is one the bus has (else `unknown`), six such lines a minute, and then a count of what it left out.

Each line carries the SHA-256 of the line before it. Files older than 30 days are deleted. Read it with `dojo audit`, by pane (`--pane claude-1`) or by time (`--since 2h`, `--since 2026-11-10T14:00`); it says where the chain breaks, if it does. A break can mean a changed or removed line, or competing writers from an older app. When a link points back to an earlier line that is still present, the check names that line and reports a possible second writer or reordering. It leaves the record unchanged. The chain does not show lines cut from the end, days removed from the start (the app removes old days itself), or a record written again with new hashes: it has no key, and nothing outside the folder keeps its last hash to compare with. So it catches an accident or a careless edit, not a program that sets out to hide what it did. The record is not a bus route, so no pane can ask the bus for it. The files are yours like any others: a harness running as you could still open them, or change them, with its own tools.

Writers sharing the folder take turns under a file lock and read the last line before appending. A busy writer makes the next one wait; a crashed writer releases its lock. Leave `.writer.lock` in place, even when the app is closed. This requires a shared filesystem that supports advisory locks; separate cloud-synced copies do not share a lock. Keep the record on a local filesystem when that guarantee is needed. Lock or write errors go to the app's standard error, not a dialog, and the bus keeps running.

<a id="build-and-run"></a>
### After an unexpected exit

Reopen your saved panes. A harness can resume a conversation only if it reported a session and still has the transcript. The terminal, unfinished input, permission dialogs and in-memory queues are lost. Check your working tree and Bocka claims before resuming the job.

Run `dojo recover` on the desktop that stopped, optionally with `--pane NAME`. Each row shows the last known state, message ID, time, sender and original destination. Look up that ID in `dojo audit`. Use the assignment and the resumed conversation to decide what remains. Write a fresh assignment for missing work and make any permission decisions again.

- **queued** means the record has a receipt and no recorded paste.
- **uncertain** means Dojo may already have written to the terminal. Check the recipient's transcript and work before sending anything.

The command never submits anything. It excludes recorded deliveries, drops, clean exits and processes that still appear to be running. Reused process IDs can hide an older queue. Only retained records with desktop identifiers are eligible. Missing writes or a truncated log can leave an incomplete picture. A broken chain stops the report.

## Build and run

```
make test    # the Swift tests, the shim's Python tests, the Runner pick test and the hygiene check
make app     # build/XyntetikDojo.app, assembled by hand and ad-hoc signed
make run     # open the app from build/
make install # copy the app to /Applications (replacing the one there) and open it
make cert    # once: a self-signed certificate so macOS privacy remembers its answers across rebuilds
make smoke   # launch proof, off screen: two panes, swapped, a click, typed keys echoed back, the bus answering; exit 0
make smoke HOST=user@box   # the same, with the pane on that host over ssh
make smoke SHOT=window.png PICKER=picker.png EMPTY=empty.png REOPENED=reopened.png   # the same, plus pictures of the window, the picker and the empty window to check the look
make stage   # a visible copy for pictures, beside an open Dojo; see below
```

`make stage` is for the README's window pictures, made from a real window that is not your working one. It builds a copy with its own bundle identifier (`com.xyntetik.dojo.stage`) and opens it as an ordinary window, empty, with nothing reopened. The make target alone sets its switch, `DOJO_STAGE=1`. The copy keeps its whole state (pane list, live file, record, outside switch, hosts and folders) in `~/.dojo-stage`, out of the folder every reader of `~/.dojo` takes for your Dojo, and runs its bus on port 7798. Unlike a smoke it contains nothing: its panes run with your own home and logins, and use the shim and pi extension already in `~/.dojo`, which it reads and never writes. It does not copy the tools there, runs no `dojo install` (so no Codex entries and no agy plugin change). `dojo audit` in a staging pane reads your own record in `~/.dojo/audit`, read only.

The version is the number in `packaging/Info.plist`, and a release is the tag `v<that number>`. The Homebrew formula (`brew install joakimpalm-zen/xyntetik/xyntetik-dojo`, in the [tap](https://github.com/Joakimpalm-Zen/homebrew-xyntetik)) builds that tag's source with `make app SWIFT_BUILD_FLAGS=--disable-sandbox SIGN=-`, and its test fails when the tag and the number in the app differ.

The pi extension tests need Node.js 22.18 or later. They check actual editor submissions, including local commands and autocomplete.

The Swift tests cover the bus and its delivery rules, the command lines (parsed back by a real POSIX shell) and the snippets; the Python tests cover the shim speaking MCP over pipes, the `dojo` command, the hooks, the install and the migration; the shell test covers the Runner pick against a stub runner and Hub. The `ci` workflow runs all of it on every pull request.

For a manual font check, compare regular, bold and italic text in a pane with the same text in SF Mono in another app at the same size. Check the stroke weight and the distance between lines as well as the font name.

For a manual title bar check, resize the window from its minimum width to a wide window. The mark and name stay together at the centre, with the native window controls on the left and Add on the right.

For a manual close check, use a disposable app session with a running pane. Click the red window close button and choose Cancel, then repeat with Cmd-W and Cmd-Q. Each attempt shows one quit prompt; Cancel leaves the same window and pane usable. Repeat Cancel several times, then choose Quit and check that the app and its pane exit with no second prompt. Also check that closing an empty window quits without a prompt, and that resizing, minimizing and restoring the window still work. Do not run this check in a session doing useful work.

<a id="ubuntu"></a>
## Ubuntu

The Linux app is the same bus and the same tools under a window of its own: GTK 4, with a VTE terminal in each pane. What the bus reads of a pane's screen comes from the same terminal model as on the Mac (SwiftTerm, with no view), so the rules for when it types are the same.

The package on the [releases page](https://github.com/Joakimpalm-Zen/xyntetik-dojo/releases) needs nothing built: `sudo apt install ./xyntetik-dojo_amd64.deb` brings GTK 4 and VTE with it, and the program carries its Swift runtime. `make linux-deb` builds that package from this source.

It needs, to build: `git`, `python3`, `pkg-config`, `libgtk-4-dev`, `libvte-2.91-gtk4-dev`, and Swift 6 with the packages its toolchain asks for (`binutils-gold`, `gnupg2`, `libcurl4-openssl-dev`, `libxml2-dev`, `libncurses-dev`, `libz3-dev`). The [README](../README.md#install-ubuntu) has the commands. To run, it needs the harnesses on your login shell's PATH, as on the Mac.

```sh
make linux           # the app, as a release build
make linux-test      # the core's Swift tests, the shim's Python tests, the Runner pick and remote setup tests and the hygiene check
make linux-smoke     # launch proof, on screen for a moment: a pane answers a typed line, tabs, a rename, a swap, the text size, the Runner strip and the picker hold, the bus answers; exit 0
make linux-smoke SHOT=window.png PICKER=picker.png   # the same, plus pictures of the window and the picker
make linux-install   # into ~/.local, with a launcher; no root
make linux-deb       # the package: build/xyntetik-dojo_<version>_amd64.deb
```

The keys are a Linux terminal's, where the Mac's are Cmd keys:

| | Ubuntu | Mac |
|---|---|---|
| Add a pane | Ctrl-Shift-T | Cmd-T |
| Copy, paste | Ctrl-Shift-C, Ctrl-Shift-V | Cmd-C, Cmd-V |
| Find in pane | Ctrl-Shift-F | Cmd-F |
| Send now: what is typed goes to the harness right away | Ctrl-Enter | Cmd-Return |
| The All tab, then the first eight panes | Alt-1, Alt-2 to Alt-9 | Cmd-1, Cmd-2 to Cmd-9 |
| The next tab, the one before | Ctrl-PageDown, Ctrl-PageUp | Cmd-Shift-], Cmd-Shift-[ |
| Bigger text, smaller, the default size | Ctrl-plus, Ctrl-minus, Ctrl-0 | Cmd-plus, Cmd-minus, Cmd-0 |

Send now writes the key each harness has for it: Ctrl-X Ctrl-S for Claude, Enter for Codex, pi and Deshi, which take a message within the turn. Antigravity takes it after its current step, on Enter or Alt-M, whichever its Queued Messages setting makes the one that sends; Dojo reads that setting from `~/.gemini/antigravity-cli/settings.json` as the key is pressed. Where the setting is absent, or Antigravity runs on a host, Dojo goes by its documented default, Queue: if yours sends immediately without saying so there, this key queues the message. Nothing is written at a permission prompt.

Find searches the focused terminal’s scrollback. In the Linux search box, Enter moves forward, Shift-Enter moves back and Escape returns to the pane.

In Deshi, [configure a separate local vision service](../deshi/README.md) to turn pasted images into descriptions for a text model.

On the Mac, Cmd-V pastes text in every pane. With only an image copied, Claude and Antigravity look for the image when the paste comes in empty; for local Codex, pi and Deshi panes, Dojo presses their own Ctrl-V. Ctrl-V is never Dojo's on the Mac: it goes to the harness, which may read the clipboard itself (Claude and pi paste text with it too).

On Linux, Ctrl-Shift-V in a local Codex, pi or Deshi pane lets the harness read an image-only clipboard with its own Ctrl-V command. Text takes priority when the clipboard offers both. SSH panes keep normal terminal paste.

What differs, because the two systems do:

- The app is one a machine: starting it again brings the open window to the front.
- A notification is a desktop notification, one a pane at most. The Ubuntu dock counts the ones still on the desktop; viewing the pane, renaming it or closing it takes its notification away. Tabs carry the mark for a pane with something unseen.
- The terminal palette follows the window. SwiftTerm on the Mac also adjusts text contrast per cell. On Linux, an application that specifies its own RGB colours can still draw low-contrast text.
- Ctrl-click opens a link, one a program marks or a plain web address.
- The terminal's font is the system's monospace at 10.5 points, where the Mac's is SF Mono. The pointer over a pane is the desktop's own.
- The window's size is kept in `~/.dojo/window`; the Mac keeps its frame in its preferences.
- While an agent runs, the machine is kept from going to sleep by itself, through the desktop's own inhibit; the Mac's App Nap has no counterpart to switch off.
- `~/.dojo` is the home folder's as the system has it, whatever `HOME` says.
- There is no package: it is built from source. No Homebrew, no code signing, no privacy prompts.

Everything else in [What it does](#what-it-does) is there on Ubuntu as on the Mac: the name's menu with the coordinator and its read grants, the label and the idle flag, the state as a shape, reopening a Runner on a host whose connection dropped, the question before quitting with sessions running, links, the bell, and text a program puts on the clipboard.

Tried on Ubuntu so far: Claude, Codex and Antigravity panes on the machine itself, with messages between them over the bus. Not tried yet: pi, panes on a host over ssh, and any machine but the one above. `make linux-test` runs what `make test` runs but the pi extension's test, which needs `node --test`; Ubuntu 26.04's own node cannot run that. The launch proof cannot click or drag, so the menus, a rename by double-click and a swap by drag are checked through the calls behind them, not the pointer.

<a id="not-built"></a>
## Not built

- Restarting panes by itself: restarting harnesses unasked is worse than an empty window, so reopening takes a press of the button.
- Resizing panes (dragging a header onto another pane swaps the two; a pane's own tab fills the window).
- Attaching to a session that was started outside the app (in a web terminal or on another screen). A pane is a session the app starts.
- A full activity heuristic for state: hooks carry the state, and the only heuristic is the 15 second still-screen rule that recovers a `running` pane from a lost Stop.
- A settings window or preferences file.
- agy on a Windows host (it runs hooks with cmd.exe), and agy's Agent Client Protocol (`agy acp`), which would be a pane of another kind.

<a id="files"></a>
## Source files

- `Sources/XHSCore/`: the bus, HTTP server, hook mapping, message delivery and launch commands. No UI. Its tests are in `Tests/XHSCoreTests/` and run with `make test`; how much of the code they reach is not measured.
- `Sources/XHSLinux/` and `Sources/CDojoUI/`: the Linux window. `CDojoUI` is the window itself in C (GTK 4, VTE); `XHSLinux` is the model over it in Swift, `LinuxModel` following `AppModel` step for step. `packaging/linux/` has the install script and the icon. The package builds these on Linux and `XHSApp` on macOS.
- `Sources/XHSApp/`: the window (SwiftUI and AppKit, SwiftTerm panes). View state uses ObservableObjects because `@State` is a macro whose plugin ships only with Xcode.
- `tools/dojo-mcp.py`: the shim (MCP server, `dojo` command, `dojo hook`, `dojo hook agy` and `dojo statusline agy`, `dojo install`, `dojo audit`). `Tests/XHSAppTests/Fixtures/`: the bytes agy wrote to a terminal in each state its composer rule is tested on, recorded whole with the account's details replaced. `tools/dojo-pi.ts`: the pi extension.
- `docs/bus-capabilities.md`: the design note for who may read or send to whom on the bus, what `read` may return, a record of bus traffic, and how an owner-approved action is told from an agent's (D21.2). The record, the redaction in `read` and the roles are built.
- `tools/snippets/`: peer-rule paragraphs and the hook and MCP config. `tools/remote-setup.sh`: the one-time install on an ssh host, POSIX or Windows.
- `.github/workflows/ci.yml` runs on every pull request. The `hygiene` job checks the tree, commits, pull request text and shell scripts. The `changes` job uses `tools/ci.py` to select builds from the paths changed since the merge base. A move tests both paths. Documentation alone needs no build. Shared or unknown paths, pushes to main, manual runs and the weekly run select every available component. The public repository uses one Mac for the selected tests, app build and smoke. Ubuntu checks the Linux build and tests and, for packaging changes, installs and starts a trial package. The `gate` job requires the selector, hygiene and every selected Ubuntu job to pass. It fails if a required job is missing, skipped or cancelled. The hosted Mac reports independently. For a change that compiles on macOS, record a local Mac run on the pull request.
- `packaging/Info.plist`, `packaging/make-icon.swift` (the icon), `Makefile`. `Sources/XHSApp/Theme.swift` holds the brand colours and the Ensō.
- `Package.swift` passes the swift-testing macro plugin path to the test target. Without it, test builds with the Command Line Tools fail on about every other run.

<a id="troubleshooting"></a>
## Troubleshooting

- Red banner "The bus could not listen": another copy is running, or the port is taken (the app waits five seconds for a copy that was just quit to let go of it first). Quit the other copy or set `DOJO_PORT`.
- No count on the Dock icon: macOS shows it only while "Badge application icon" is on for Xyntetik Dojo in System Settings, Notifications. Builds before 2026-11-10 asked for alerts only, so that switch may be off or missing until the app has asked again (it does with its next notification). `~/.dojo/notifications` says what macOS allows the app, written at launch and after each request: `badges enabled` is what the count needs.
- A pane stays `starting`: a startup dialog waits for you, or the harness has not reported its session start yet. Your first prompt in that pane clears it (its Stop makes it `idle`).
- `/resume` in a pane lists other sessions than your terminal does: Claude Code lists sessions per folder, so give the pane the same start folder.
- A pane turns red at once: the harness is not on your login shell's PATH (the pane shows the error), or the ssh connection failed.
- A remote pane ends with `Argument list too long`: its folder name holds thousands of backslashes or apostrophes. The command is quoted once for each of the three shells that read it, in a way fish also reads, and that costs 34 bytes of the command for each backslash and 53 for each apostrophe (1 and 40 before fish was supported).
- A remote pane ends with `Dojo: the bus could not be reached through the tunnel of this pane`: the pane's port on the host did not lead to this Mac's bus. The line ends with what was found: `bus not reachable` (nothing answered on the port: it was taken, with ssh's own `remote port forwarding failed` above, or the host's sshd has forwarding off, `AllowTcpForwarding`), `bus refused (401)` (the port led to another bus, such as another Mac's pane on the same host), `the answer was not from a bus that knows this pane` (another program holds the port), or `the dojo command on the host could not be run` (asked three times, a second apart: it was being written, or the host's `python3` is there and does not run, such as a wrapper to an interpreter that was removed; then repair `python3` there first). Add the pane again: it picks another port. The check takes a twentieth to a fifth of a second of a start that works on a macOS or Linux host and a third to four tenths on a Windows host, and up to ten seconds when a program on that port takes the connection and never answers. Three hosts are not checked and start as before, without hooks: one with no shim (`dojo install` never ran there), one whose shim is from before the call, and one with no `python3` at all. A POSIX host needs `/bin/sh`. On a Windows host the pane ends with that line but does not turn red: its OpenSSH server passes on no exit status from a session with a terminal.
- A remote pane says `ssh: connect to host ... No route to host` while the host is up: macOS Local Network privacy. Allow the app under System Settings, Privacy & Security, Local Network (the app asks the first time it connects; a rebuilt app may ask again).
- A Windows pane shows `bash.exe is not recognized`: MSYS2 is not at `C:\msys64` and the ssh session does not name it in `DOJO_MSYS2_BASH`.
- Claude Code on a Windows host draws its prompt near the top of the pane rather than at the bottom. That is how it renders on a Windows console; the pane passes the right size (`make smoke HOST=...` prints it) and resizes reach the host.
- `dojo: not inside Xyntetik Dojo`: `DOJO_TOKEN` is set only in panes the app started.
- A pi pane answers on its own screen instead of over the bus, and says it has no tools: the model is not calling tools. The pane launches pi with its four tools; a small model may still ignore them.
