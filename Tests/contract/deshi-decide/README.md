# Deshi desktop decisions, wire v1

While the terminal asks the owner about a tool call, Deshi can ask the Dojo desktop too. The desktop can allow
that one call once or deny it. It can never remember a grant, widen one, or answer anything else. The terminal
keeps reading keys the whole time and decides when it answers first.

## Who gets it

Dojo sets `DOJO_DECIDE_SOCKET` only for a local Deshi pane that it starts directly, so that Deshi's parent is the
process listening on the socket. The value is the absolute path of a Unix socket in a folder of its own, owned by
the user and closed to everyone else (mode `0700`).

Deshi uses it only in an interactive terminal session: not in print, JSON, RPC, stream-json input or unattended
runs, and not when the bus token is missing. A Deshi started by a tool never uses it: every tool shell has the
variable removed, and a Deshi marked `DOJO_DESHI_CHILD=1` ignores it. The environment alone is never trusted. Before
anything is sent, Deshi checks each time:

- its parent process id, read at startup, is above 1 and is still its parent;
- the socket is a socket owned by the effective user, and its folder is a folder owned by that user with no access
  for group or others (no links);
- the kernel's record of the connection (`SO_PEERCRED` on Linux, `LOCAL_PEERPID` and `getpeereid` on macOS) names
  that parent process and the effective user.

If any check fails Deshi closes the connection without sending a byte, and only the terminal asks. There is no
fallback to TCP or the bus.

## Which prompts

Only the main session's prompt for a plain `bash` call, in v1:

- the arguments are `command` and nothing else that changes how it runs (`background` and `fresh` may be present
  only as `false`, their default; `timeout_secs` or anything else keeps the prompt in the terminal);
- Runner did not synthesize the arguments;
- the command is not empty, at most 4096 bytes, and has no character that shows differently from what runs: no
  control character other than tab and newline (so no escape sequences, NUL or carriage return) and no invisible or
  direction-changing one;
- the persistent shell is still in the workspace Deshi started in. After a `cd` elsewhere the desktop could not
  say where the command runs, so the terminal asks alone.

Edit and write, sub-agent prompts, MCP tools and imported-hook confirmations stay in the terminal.

## The conversation

One connection per prompt, opened once the prompt is on screen and the terminal reads keys. Deshi sends one offer
line (`offer-bash.json`, compact, ending in a newline). The offer's `approval_id` and `run_id` are the ones on the
`PermissionRequest` hook of the same prompt; the hook goes over the bus and may arrive before or after the offer.
`preview.text` is the whole command, exactly as it will run. Deshi then waits for the answer without closing its
side.

The desktop answers at most once: one decision line (`decision-allow-once.json` or `decision-deny.json`, compact,
ending in a newline) and then the end of the connection. It reads the whole offer first: on Linux, closing with
part of the offer unread ends the connection with a reset, and the decision does not count. The desktop may also
close without a decision at any time; the terminal goes on asking.

Deshi applies a decision only when the whole offer went out, the answer is exactly one line with exactly the keys
`v`, `type`, `approval_id` and `decision`, `v` is 1, `type` is `decision`, `approval_id` is the offer's, `decision`
is `allow_once` or `deny`, and the desktop closed after it. A key typed in the same moment still decides. Anything
else, including more than 64 KiB, closes the connection with no decision.

The desktop has 2 seconds to take the whole offer. Then Deshi closes the connection and only the terminal asks.

The connection ends with the prompt, however it ends: the terminal answers, the desktop decides, the run is
cancelled or Deshi exits. A decision written after that reaches nothing.

## The hook

`PermissionResolved` names who answered in `by`: `terminal` or `desktop` (`permission-resolved-desktop.json`). A
desktop answer is always `allow_once` or `deny`.

Neither the offer nor the decision goes to the bus, a hook, a log or Deshi's diagnostics.

## Older versions

An older Deshi ignores `DOJO_DECIDE_SOCKET`, so the desktop never hears from it. An older Dojo does not set it, so
Deshi asks in the terminal alone.

## Fixtures

The ids are synthetic. `DESHI_UPDATE_DECIDE_FIXTURES=1` rewrites `offer-bash.json` and
`permission-resolved-desktop.json` from what Deshi builds; read them before committing. The decision fixtures are
written by hand and are what Deshi must accept.
