# Deshi's hooks to Dojo

What Deshi posts to Dojo's bus at `POST /hook`, with the pane's `X-Dojo-Token`. Each hook is a JSON object with
`hook_event_name` and `seq` at the top level: `seq` counts the hooks of one Deshi process from 1, and Dojo drops a
hook whose `seq` is not above the last one it took. The pane is the one the token belongs to. No hook names its pane.

- `v0/` has the hooks of one run as Deshi 0.4.0 sent them.
- `v1/` has the same run as Deshi sends it now, in a pane Dojo started for a Bocka assignment.
  `ordinary-session-start.json` is a pane started without one. `runner-turn-sent.json` and `runner-turn-ended.json`
  are the two reports of one model request in that run, outside the numbered run.

Deshi's tests send this run and compare each hook with its file, field for field (`deshi/src/dojo.rs`). A test also
checks that every field of a `v0` hook is in its `v1` hook with the same value, apart from `seq`. All ids in the files
are made up.

## Version 1

Fields are only added. Dojo ignores a field or an event name it does not know. No hook gained a `session_id`: Dojo
takes one on a hook other than `SessionStart` as a session that can be resumed.

Every hook:

| Field | |
|---|---|
| `v` | `1` |
| `assignment_id` | `DOJO_ASSIGNMENT` from the environment, only when it is a canonical lowercase UUID. Missing for an ordinary pane. It only correlates: the pane's assignment is the one Dojo gave it. |

A run is one prompt and the agent's work on it, up to its `Stop`. Deshi makes its `run_id`, a lowercase UUID, when
the run begins. The hooks below name it while the run is under way.

| Event | Fields before | Added |
|---|---|---|
| `SessionStart` | `model`, `session_id` | `permission_mode`: the mode in effect after flags and settings, one of `plan`, `manual`, `accept-edits`, `auto-review`, `auto`. `unattended`: true or false. |
| `UserPromptSubmit` | `session_id`, `prompt` | `run_id`, and `permission_mode` for this run (it can change between runs). |
| `PermissionRequest` | `tool` | `approval_id`: a fresh lowercase UUID for this one prompt, never the tool call's id. `tool_call_id`: only when it matches `[A-Za-z0-9_.:-]{1,64}`. `paths`, `paths_omitted`: see below. `run_id`. |
| `PermissionResolved` | new | `approval_id`, `tool`, `decision` (`allow_once`, `allow_scope`, `allow_session`, `deny`), `by` (`terminal`), `run_id`. What the owner answered at Deshi's own prompt. |
| `PostToolUse` | `tool` | `tool_call_id` as above, `status` (`success`, `changed`, `rewritten`, `unchanged`, `invalid`, `refused`, `failed`, `cancelled`, `interrupted`), `effect` (`none`, `changed`, `unchanged`, `unknown`), `paths`, `paths_omitted`, `run_id`. |
| `Stop` | `session_id` where it was sent before; `reason`, `count` and `limit` for a run stopped before its end | `stop_kind`, `run_id`. |
| `TaskProgress`, `Notification`, `SessionResume`, `UserInputSubmitted` | unchanged | only `v` and `assignment_id` |

`stop_kind` says how the run ended, as Deshi knows it: `turn_ended` (the model ended its turn without asking for a
tool), `cancelled`, `error`, `blocked` (a prompt hook refused the prompt), `incomplete` (a limit stopped it; `reason`
says which) or `exit` (Deshi is ending). None of them says anything about a task: whether one is done is in the plan,
with its evidence.

**Paths.** Only for the file tools `edit` and `write`: in `PermissionRequest` the file the tool would write, and in
`PostToolUse` the file it changed, when its status is `changed`. A shell command is never read for paths. Each path is
relative to the working folder, with `.` and `..` resolved by their text, made of plain names only, valid UTF-8
without control characters and at most 240 bytes. A path outside the working folder, absolute or climbing out of it,
is not named. Neither is one in an extra workspace folder. At most 20 paths are named; `paths_omitted` counts the rest
and is there only when it is above 0.

No hook carries a command, tool arguments, file content or a secret. `prompt` in `UserPromptSubmit` and `question` in
`Notification` are as before.

**Commands that Deshi's tools run** (`bash`, the persistent shell, background jobs, goal checks and hooks) keep the
pane's `DOJO_TOKEN`, `DOJO_PORT`, `DOJO_PANE` and `BOCKA_*`, so the `dojo` command and Bocka work there. They get
`DOJO_DESHI_CHILD=1` and lose `DOJO_ASSIGNMENT` and `DOJO_RUNNER_ROLE`. A Deshi started there posts no hooks at all,
so the pane's hooks come from its own Deshi only. Its bus tools, such as `dojo_send`, still work.

## RunnerTurn

One model request, for Dojo's Runner controller, in the form the Pi extension sends (`tools/dojo-pi.ts`). Deshi sends
it only when Dojo bound the pane to a local Runner role (`DOJO_RUNNER_ROLE` is `primary` or `helper`), and only for
the requests of its own agent loop. Two reports go out for each request: one when it is sent, with `request_id`
(the `X-Request-Id` Runner gets), `run_id`, `session_id` and `sent_at`; and one when it ends, with `first_visible_at`,
`ended_at`, `finish_reason`, `context_tokens`, `usage`, `harness` and `runner_telemetry` as well. A request that was
cancelled or failed ends with `harness: {"cut_off": true}` and no `finish_reason`, `first_visible_at` or `usage`.

Every value comes from Runner's answer, and only when it is there in the expected form: a count is a whole number of
0 or more, a code is a short lowercase word, and `runner_telemetry` keeps only the fields the Pi extension keeps.
`context_tokens` is Runner's `total_tokens`, else prompt and answer tokens, else what `runner_telemetry` says was read
and made. A field Runner did not send is `null` or missing, never 0. A report larger than 64 KiB is not sent. Dojo
takes `turn` only, filters it again, and gives the pane to the controller by its token. Times are UTC to the
millisecond; the files have made-up ones.
