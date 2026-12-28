# Xyntetik Deshi (`deshi`)

A Dojo-native Rust coding agent built specifically for local models served by [Xyntetik Runner](https://github.com/Joakimpalm-Zen/xyntetik-runner) (and compatible with vLLM / OpenAI-compatible local servers).

Unit tests and scripted checks with mock Runner and MCP servers run without a GPU. Use the [smoke suite](evals/smoke-suite.json) to measure task completion, generation speed and cache reuse on your own model and Runner.

## Features

### Built for Xyntetik Runner & Local Models
* **Native single binary, tiny RAM footprint:** Zero Node.js/Python runtime so local models keep maximum unified memory / KV cache.
* **Exact Runner wire telemetry:** Reads `runner_telemetry` directly (`generation_tok_s`, `prefill_tok_s`, `prompt_cached_tokens`, `prompt_reuse`, `first_visible_seconds`, `reasoning_budget`, `loop_guard`, `closure`, `speculation`) and falls back cleanly to standard OpenAI/vLLM `usage` + wall-clock timing.
* **Encapsulated thinking:** Demuxes structured `reasoning_content` / `thinking` deltas AND inline `<think>...</think>` tags into a collapsible dimmed block (`collapsed`, `expanded`, or `hidden`) without replaying stale thinking text into later turns.
* **Terminal layout.** The input field stays below the conversation as the pane resizes. A long draft wraps above the footer, and suggestions open below it. Prompts and tool output are set apart from the reply, and each tool result shows how long it ran. The footer shows permission mode, context use and decoding speed. Warnings stay with the reply. Use `/stats` for session details. Only print runs (`-p`) add a statistics box after each request.
* **Context-aware discipline:**
  * Soft working context cap scales to 85% of the model's real `context_window` (or custom `--soft-context`), calibrated on real server `prompt_tokens`.
  * **KV-cache-aware hysteresis batch pruning:** Leaves history untouched until hitting the high watermark, then supersedes stale file reads and batch-prunes down to the low watermark in one shot so subsequent turns stay `prompt_reuse: extended`.
  * **Token-thrifty tools:** `outline` symbol/heading indexer, context-scaled `read`/`bash`/`grep` budgets, atomic multi-edit `edit` with a 10-line numbered mismatch window, ephemeral read-only `explore` sub-turns, lazy `mcp_search` activation when `>8` MCP tools are connected, and multi-turn `bash` error loop detection.
* **Static-prefix KV discipline + Runner `context_id` pinning:** Freezes workspace `AGENTS.md`/`CLAUDE.md`, skill catalog, and `--append-system-prompt` into turn 0 and pins via Runner's `POST /v1/runner/contexts` (`--pin-context`, graceful fallback if unsupported).
* **Closure safety guard:** If Runner's truncation closer synthesized missing tool arguments (`runner_telemetry.closure`), mutating tools always require explicit approval, even in `auto` mode.

### Dojo-Focused Harness Capabilities
* **MCP client (stdio JSON-RPC 2.0):** Connects to servers in `~/.dojo/mcp.json`, `<cwd>/.dojo/mcp.json` for trusted projects, and `--mcp-config <path>`. Server tools support scoped approvals and interactive management through `/mcp`.
* **Skills & Prompt Templates:** Auto-discovers `SKILL.md` skills (`~/.dojo/skills`, `.dojo/skills`, `.claude/skills`, `--skill`) and prompt templates (`.dojo/prompts` with `$ARGUMENTS` / `$1..$9`), invocable via `/<name>` or `/skill:<name>` / `/prompt:<name>`.
* **Branching session tree:** Append-only JSONL stores a conversation tree. `/session pick` opens saved sessions and offers rename, clone, and branch actions. Branch switching can keep files or explicitly restore recorded checkpoints. `/fork` starts a new session from an earlier user message.
* **Tools and approvals:** Deshi previews edits, shows exactly what a remembered Bash scope covers, and supports persistent allow and deny rules. Foreground `bash` keeps shell state across calls, and background jobs can be polled or stopped. `--tools` and `--exclude-tools` filter the tools a model can call.
* **Two-tier compaction & deterministic hooks:** Tier-1 deterministic tool-output pruning + Tier-2 structured LLM compaction (`/compact`), plus `PreToolUse` / `PostToolUse` shell hooks (`.dojo/deshi.json`).
* **Dojo integration:** Dojo receives session state, progress, and input requests. With the Dojo bus connected, `dojo_delegate` can send an assignment and optionally wait for the matching peer report. `dojo_send` handles plain messages. The tools follow the pane's capabilities.
* **Built-in eval suite:** Run reproducible coding tasks via `--eval evals/smoke-suite.json --eval-out report.json`.

### Interrupted generations

Every profile, including the default interactive profile, treats a length stop as incomplete. A streamed fragment may be visible, but Deshi keeps it out of history and skips any partial tool calls. With steps left, Deshi retries once. A second cut ends the turn with an error. A completed answer with a reasoning budget notice is still usable.

### Edit accounting

The built-in evaluator and paired comparison report `edit_emitted`, terminal `edits` counts and `edit_failures`. Missing outcomes leave counters unknown. For tasks marked `require_edit`, `edit_instruction_followed` records whether edit changed bytes, separately from file verification and the failure limit. Shell commands alone provide no evidence that edit ran.

### Tool results

Each JSON `tool_result` retains the call ID, name, summary and `ok` flag. Its `status`, `dispatched` and `effect` distinguish a refusal or cancellation before dispatch (`none`) from an interruption after dispatch (`unknown`). A shell exit reports success or failure with unknown effect. Only file evidence establishes changed or unchanged content. Rewriting identical bytes succeeds, while an edit that would leave the file unchanged skips the write.

In unattended mode, only refusals print `DESHI_REFUSAL` on stderr. Other unsuccessful calls print `DESHI_TOOL_RESULT` with the same status, dispatch flag and effect as the JSON event. Temporary hints go to the next request and stay out of saved tool results.

## Build & Install

```sh
cargo build --release
cp target/release/deshi ~/.local/bin/deshi
```

## Usage

```sh
# Interactive session against local Xyntetik Runner (default http://127.0.0.1:8080/v1)
deshi

# Against vLLM or another OpenAI-compatible local server
deshi --url http://127.0.0.1:8000/v1 --model Qwen/Qwen3-30B-A3B

# Read-only code review (filtered tools + NDJSON event stream)
deshi --permission-mode plan --tools read,grep,glob --mode json -p "Audit error handling in src/"

# Served model IDs, optionally filtered by a fuzzy search
deshi --list-models qwen

# A saved session's active branch as HTML, offline (default: beside it with .html; never overwrites)
deshi --export ~/.dojo/deshi-sessions/<project>/<id>.jsonl [out.html]

# Run smoke eval suite against live Runner
deshi --eval evals/smoke-suite.json --eval-out eval-report.json
```

### Sessions and workspace changes

* `/session` shows the active session. `/session pick` and `/resume` open the picker. Press `Esc` or `Ctrl+C` to leave a picker without selecting anything. Use `/resume <id|number|name>` to switch directly.
* `/new [name]` starts a session. `/name <name>` renames it, and `/name --suggest` proposes a title. `/clone` copies the active branch and `/fork [number|node-prefix]` branches into a new session from a user message. `/import <path>` opens an existing JSONL session. `--no-session` keeps session data in memory.
* `/tree [node-prefix]` browses or switches branches. Use `--restore-files` to restore checkpoints recorded by `edit` and `write`. Review changes made by shell commands separately. Use `--summarize [instructions]` to ask for a branch summary. `/clear` resets the active conversation to its root.
* `/diff worktree`, `/diff staged`, and `/diff turns` inspect working, staged, and per-turn changes. `/diff review [worktree|branch REF|turn N|staged] [-- focus]` starts a read-only review. `/diff review staged --commit` adds commit drafting after review. `/review [base] [focus]` and `/commit [instructions]` remain direct shortcuts.
* `/undo` reverts the latest recorded turn's file changes. `/checkpoints` lists recorded changes.
* `deshi changes --session-id ID` lists the file changes that session recorded, from its checkpoints only. Run it in the session's workspace, or name it with `-C`; `--session-dir` names a session folder of your own. It reads nothing but that session's file and writes nothing. `--json` prints one object, `deshi.changes.v1`: `session_id`, `changes` (each with its checkpoint, node and tool call ids, the path relative to the workspace, `kind`, the snapshot sizes and whether `/undo` undid it) and `omitted`, the counts of what was left out. With `--json --diff` each text change carries its unified diff, at most 16 KiB each and 256 KiB in all. A session that is not there, or belongs to another workspace, is an error, never an empty list.
* `/copy` (also `Ctrl+X`) copies the last assistant reply with OSC 52. `/export [path|html|jsonl]` exports the conversation. `/debug [path]` writes a diagnostic log.

### Models, planning, and context

* `/model` lists the primary and helper model choices. `/model primary <name|number>` switches the main model, and `/model helper <name|number|off|default>` changes the helper for this session. `/model <name|number>` is the primary-model shortcut. Use `/settings set helper_model <name>` to save a default. A separate `helper_url` is set in global settings.
* `/think [collapsed|expanded|hidden]` controls display. `/thinking [level|cycle|default]` (also `Shift+Tab` to cycle) controls the model's reasoning level. `/stats` shows speed and token use, and `/context [N|json]` breaks down context usage.
* `/compact [instructions]` summarizes older context with optional focus. `/compact prune` removes stale tool output in a batch.
* `/side` opens an isolated read-only turn. `/btw` asks a side question, and `/advisor` asks for a second opinion using the reviewer profile by default. `/agents [name] [prompt]` lists profiles or runs a named profile.
* `/plan` enters read-only planning mode. `/plan approve` approves the proposed plan, and `/plan approve --goal` starts a verified goal. `/goal [--verify CMD|--reviewer] <objective>` starts a goal directly, and `/goal status`, `/goal pause`, and `/goal resume` manage it. `/tasks` shows the current checklist.
* `/arena --models A,B [--verify CMD] -- <task>` compares candidates in linked Git worktrees. `/arena merge N` fast-forwards to a reviewed, committed candidate.

### Permissions and resources

* A permission prompt takes one key: `y` allows once, `s` remembers the offered scope, `a` allows the tool for the session, and `n`, `Enter` or `Esc` deny. Only a single key press answers. Typed text, a paste, or an answer key with more input right behind it denies, and the prompt says why. Keys still waiting after an answer are dropped, so they never become a steer or a prompt.
* `/mode [plan|manual|accept-edits|auto-review|auto]` switches tool permission mode. `auto-review` can ask the configured helper to approve a small source or documentation change in a trusted project. Existing rules run first. Shell calls continue to use their existing approval scopes. The session log records the review decisions.
* `/permissions` lists effective rules. `/permissions [project] allow RULE` and `/permissions [project] deny RULE` persist them. Use `remove-allow` or `remove-deny` to remove a rule. Selectors include `tool:<name|prefix*>`, `bash:<literal words>`, `path:<prefix>`, and `mcp:<server>`. Denies take precedence across global and trusted-project settings.
* `/settings` inspects or edits `~/.dojo/deshi.json` and project settings. `/trust [on|off|reset]` manages project trust, `/reload` refreshes resources, and `/hotkeys` lists active keybindings.
* `/add-dir [path]` manages extra workspace directories. `/init [--yes]` prepares `AGENTS.md` from a read-only review. `/doctor` or `deshi doctor` checks the backend and integrations.
* `/skills` lists skills and templates. `/learn <file|folder|url>` previews a new project skill before saving it in a trusted project. `/memory` manages persistent project memory. [Review an offline comparison](docs/lesson-review.md) with `/learn --lesson <name>`.
* `/mcp` manages MCP servers, `/import-config <claude|codex>` previews and imports supported MCP servers and hooks, and `/lsp` shows the availability of language-server tools enabled with `--lsp` in trusted projects.

### Input and automation

* `Shift+Enter` or `Ctrl+J` inserts a newline. Typing `/` lists matching commands, skills and prompt templates below the draft. `Tab` completes paths, `@` file mentions and command names. `Up` and `Down` pick a suggestion, and `Enter` or `Tab` puts it in the draft for review. `Ctrl+G` opens the configured editor.
* In a draft of several lines, `Up` and `Down` move between lines and reach history from the first or last line. `PageUp` and `PageDown` move through a long draft. `Alt+B` and `Alt+F`, or `Ctrl` or `Alt` with an arrow key, move by word. `Alt+Backspace` deletes the word before the cursor, and `Alt+D` the word after it. `Ctrl+Y` pastes deleted text and `Alt+Y` then cycles older deletions. `Ctrl+-` undoes the last draft edit.
* `Ctrl+O` expands or collapses tool output, and `Ctrl+T` shows or hides the thinking text of later answers. `/hotkeys` lists the keys, and `~/.dojo/keybindings.json` can move the configurable ones.
* While a turn runs, `Enter` steers, `Alt+Enter` queues a follow-up, `Alt+Up` returns queued messages to the draft, and `Esc` stops the turn. The same editing keys work there.
* `!cmd` runs a user shell command and adds the output to the conversation. `!!cmd` runs it locally and keeps the output out of model context.
* `--mode json` emits Deshi's compact NDJSON events. `--mode rpc` accepts commands on stdin and returns correlated acknowledgments. `--input-format stream-json`, `--json-schema`, and `--print-timeout` support scripted runs. See the [event definitions](src/events.rs) for the wire format.

Use `/help` or `deshi --help` for the full command and flag list.

### Long sessions

A new prompt starts an assignment. Steering and queued follow-ups amend it. Retry notices, hook continuations and branch summaries stay separate. Session entries and compacted views record the source and assignment locally. A redeemed Dojo ticket starts fresh delegated work and grants no approval. Pasted sender tags cannot establish authority. Legacy input has no source label. Compaction pins the assignment and the newest amendments fitting a quarter of the usable budget. Older amendments can be summarized. A cancellation retires the active assignment on that branch.

Automatic compaction starts above 82% of the soft window remaining after the response and tool schemas. The estimator uses one token per four UTF-8 bytes rounded up, plus message and call framing. Deshi reserves the system prompt, latest summary, active request and its corrections, then protects the newest complete groups fitting one third of the remainder, up to 20,000 tokens. When Runner reports a larger prompt than estimated, automatic compaction scales the retained history budget down by the measured ratio. When space runs out, the exact request takes priority over expansions such as file attachments and environment context. If the instructions alone exceed the budget, the turn stops with `context_limit`. Older outputs keep the beginning and end. Oversized groups may be shortened or summarized. Manual compaction focuses on the current request. A server overflow allows one retry with at most the last batch.

A failed summary leaves the previous handoff intact. Automatic retries wait for one sixth of the usable history budget in new tokens, bounded to 512–4,096. Deshi tracks both measured prompt growth and new message estimates so dense text and pruning do not hide progress. Manual `/compact` can retry sooner. Compaction requests thinking off and sends no sampling overrides, even with `--temperature`. Inkling can still reason at minimum effort. Its summary allowance uses up to 2,048 configured output tokens. After a failed summary, exceeding the usable history budget triggers batch pruning toward two thirds of that budget. Other requests inherit an explicit temperature, including zero. Saved summaries apply only to descendants of their recorded branch position. Export and undo retain the original transcript.

### Inkling workers

Deshi recognizes Inkling 2 Mini names, including selective GGUF filenames. Choose `--profile inkling-2-mini`, `--profile default` or `--profile auto`, or set `settings.profile`. The mini profile limits tools to read, bash, edit and write. The normal tool filters can narrow that set. Each edit takes one replacement. Main calls on Inkling 2 Mini use medium reasoning effort by default. Explicit thinking settings take precedence. Deshi reminds the model to leave time for its final answer in the last three rounds. For native Inkling 2 Mini on Runner, intermediate reasoning accompanies tool calls in memory only for the current request. It is discarded at a new user input or context rewrite and excluded from saved sessions, exports and helper requests. Bash waits in the foreground for 60 seconds by default. Set `timeout_secs` up to 3,600 for builds. The worker allows 200 main model rounds so multi-file work can continue across compactions while still bounding loops. Other models default to 32. `--max-steps` overrides both. A batch counts as one round. The total guard across follow-ups is eight times the limit. A stopped task emits `stopped` with reason, count and limit, and fails a headless run.

Only pass `--unattended` for an authorized worker. It allows automatic tools, preserves explicit permission modes, rules, trust and hook checks, and refuses requests needing human input. Synthesized mutations require a fresh complete call. Model detection grants no permissions. The existing skip-permissions option still prompts about synthesized arguments in an interactive pane.

Use `dojo send <deshi-pane> --new-task <text>` for a new assignment. Dojo queues it until idle. Deshi verifies the one-use assignment with the bus and opens a new session. The old session remains resumable. Files and project rules stay in place. Session approvals, shell state and jobs, plans, checklists, goals and conversation context reset. Ordinary peer messages, including quoted commands and typed assignments, remain follow-ups.

The persistent shell sources each command in the same process. Bash runs with POSIX mode off so a missing sourced file or readonly assignment can fail without losing the session. A fatal expansion such as `${X:?message}` with X unset can still end Bash. Deshi reports the diagnostic and reset. The next command starts in the workspace without the previous shell's exports. A top-level `exit N` returns N and preserves the working directory and exports. Use `fresh: true` for a disposable shell. Timeout, local cancellation or a lost shell resets the process group. Runner cancellation applies to generation. Esc, Ctrl-C or RPC abort stops local work.

Saved full outputs have a 64 MiB limit per session. A capture stops writing at that limit and keeps a head and tail preview. Completed files expire oldest first. Export includes retained files. With `--no-session` the temporary directory is removed on exit.

### Testing workers

Run `python3 scripts/test.py --all-targets` for the scripted worker and integration checks. It runs `cargo test --locked` under an empty temporary home and fails if anything is left there. Give persistent test sessions an explicit temporary directory. Set `LONG_WAIT=1` when running `python3 scripts/test.py --test worker` to include the six-minute foreground command.

To run the same tasks with Deshi and Pi, build Deshi with `cargo build --locked` and install Pi. Run `scripts/verify-pi-parity.sh --offline` to check the installed version and CLI options.

Start a dedicated local Runner with a 12,288-token context, loop guard and reasoning telemetry enabled. Use a disposable environment. Both clients can execute model-generated shell commands. Each trial gets a new workspace and home directory. The verifier is staged after the client exits.

```sh
python3 scripts/compare-workers.py --port "$PORT" --model "$MODEL_ID" \
  --runner-revision "$RUNNER_REVISION" --rounds 3 --out comparison.json
```

For a local diagnosis with the suite’s synthetic files, add `--capture-local`. Each trial gets a directory in a new `comparison.json.private-trials/` beside the report. Numbered files pair the raw model request with its reply body (JSON or streamed events), including auxiliary calls. The folder also contains worker tool events and stderr. Deshi events give a tool result summary. The next request contains the result as sent to the model, when there is a next request. A disconnect can leave a partial reply. Existing folders are refused. Capture is off by default.

Keep the private folder on this machine, outside any synced location. It may contain prompts, model output, command arguments, file contents and paths. The JSON report omits transcripts but can still identify models and source revisions. Review it before sharing.

The relay counts all requests, including compactions, and reports main rounds separately. Missing counters propagate to the totals. A long-task trial needs a post-compaction write to `final.txt` to count as conclusive.

For `single-edit` and `fail-then-fix`, `edit_instruction_followed` requires a change to the requested path. `first_edit_round` starts at 1 and `calls_before_edit` counts prior tool calls, including any earlier in the same round. `edit_survived` compares the final bytes with one exact replacement replayed on the fixture. Missing outcomes, ambiguous attribution and edits that cannot be replayed leave the affected evidence null.

`file_passed` records the original file check even at a step limit. The repair task also reports `build_unchanged` and `repair_passed`, which requires the file check, a byte-identical build script and a successful run of its original source. `worker_build_rerun` counts only explicit worker invocations of `python3 build.py` or `python3 ./build.py`. Compound shell commands can leave this unknown. These observations leave the existing pass criteria intact.

## License

Apache 2.0 (see [LICENSE](LICENSE) and [NOTICE](NOTICE)).

### Comparing one reviewed change

The default `scripts/compare-workers.py` pairing remains Pi and Deshi. For a same-model comparison, add `--candidate edit`, `--candidate procedure` or `--candidate skill` and `--candidate-file FILE`. Supply only the replacement edit description, the additional procedure or one reviewed SKILL.md, respectively. Leave the baseline unchanged. Use `--suite FILE` only with trusted fixtures because the verifier runs local commands. Use an isolated environment for the workers and verifiers.

Record the budget, stop rule, model, Runner revision and task set first. Each pair starts in separate fresh workspaces. Order reverses each round. The report hashes the candidate and checks the actual requests. Skill availability does not prove that the worker read it. Missing variant evidence makes a result inconclusive. Keep private captures separate. Compare completion, file checks, retained edits, worker build results, independent verification, loop interventions, token usage and total wall time including misses. Divide cost by successes only when at least one task passed.

### Paste an image into a text conversation

Start a separate local vision service that accepts image data URLs at its OpenAI-compatible chat endpoint. Use a different port from the text model. In Deshi, set the vision base URL with `/settings set vision_url http://127.0.0.1:8081/v1` and select the served model with `/settings set vision_model MODEL`. Only global settings can select this service. Use `/settings unset vision_url` to turn it off.

In an idle local Deshi pane, paste an image with Cmd-V on Mac or Ctrl-Shift-V on Linux. An image-only clipboard sends Ctrl-V to the composer. Text wins when both are available. Mac uses AppKit through osascript. Linux requires wl-paste on Wayland or xclip on X11 and a PNG clipboard format. File paths remain text.

The draft holds up to four images, each up to 8 MiB. On Enter, the vision service receives each image separately with a description request. The text model gets your words and labelled descriptions in place of the markers. If a request fails, press Enter to retry, delete its marker to remove the image, or use Ctrl-C to clear the draft. Successful descriptions are reused on retry. Closing a pane discards any pending images.
