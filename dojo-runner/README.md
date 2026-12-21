# dojo-runner

Dojo's control plane for managed [Runners](https://github.com/Joakimpalm-Zen/xyntetik-runner): one supervisor
for each user, which starts, watches and stops Runner processes, and a command line that talks to it. A desktop with this helper beside its executable can inspect the supervisor without starting it.
The controller keeps its records under `~/.dojo/runner-control`. Existing Runner pane settings stay in `~/.dojo/runner`.

It manages Runners on this machine. Use `dojo runner` for the same commands in an installed Dojo suite.

```sh
cargo build --release --locked
dojo-runner version check                  # the newest release
dojo-runner version install 1.25.1         # beside the others, in ~/.dojo/runner-control/versions
dojo-runner start worker --profile small   # ~/.dojo/runner-control/profiles/small.json
dojo-runner list
dojo-runner status --if-running            # looks only: starts no supervisor and makes nothing
dojo-runner logs worker --follow
dojo-runner stop worker                    # waits for the running turns; --now does not
dojo-runner shutdown
```

It builds with Rust 1.89 or newer; `make runner-oldest-rust`, one folder up, checks that.

The smallest profile:

```json
{"schema": "dojo.runner.profile.v1", "profile_id": "small", "model": {"path": "/models/small.gguf"}}
```

Save the document with `dojo-runner profile save small.json`. Use `dojo-runner profile options small` to see which
settings the selected Runner and model can use, then `dojo-runner fit --profile small` to check memory.
Add `"server": {"context": {"mode": "auto"}}` to have Runner estimate a context at each start. The controller checks
262144, 131072, 65536, 32768, 16384, 8192 and 4096 tokens. It includes the trained or runtime limit when
below the top preset and skips sizes above that limit. For layer-based placement it prefers full GPU offload.
If no preset fits on the card, it can choose the largest split that fits both memory budgets at the requested
context and cache format. For direct placement, Runner reports device and host bytes separately. The controller
checks both pools and preserves the native cache format. When no size fits, it takes 16384 tokens (or the
limit when smaller) with a warning that the model may page. The Runner tab's preview asks the same questions and shows each
answer. Available memory can change between the preview and the start.

On Apple silicon, the preview counts unified memory once. Metal can run every layer, share layers with the
CPU or run individual operations in a CPU graph. Older Runner versions can report a host memory estimate
without saying where the work runs. Dojo shows “GPU placement unknown” when the GPU is visible and the
report leaves that question open. A selected Inkling device plan can identify Metal or CUDA even when
Runner leaves the GPU name blank.

The desktop sends `fit.check` a catalogue model and a `preview` object with the context and device preferences.
It plans against temporary headers from one revision. The answer includes the exact files, revision and download
size together with the same steps as a local preview. The controller checks the requested selection again on pull.

The desktop preview includes `launch.binary`, `launch.arguments` and `launch.environment` for the checked profile.
The argument builder is shared with server startup. It uses `PORT` and `PID` for the managed port and parent
process ID. A catalogue preview uses `MODEL_DIR` for the future download folder. Only model-specific profile
settings appear in the environment. The desktop displays the preview as text and never executes it.

For a local file, `fit.preview` accepts `cuda_opt_in: true`. The controller asks Runner to identify the model
before applying any opt-in flag. With Runner 1.26, only Inkling 2 Mini needs `RUNNER_INKLING2_CUDA`. Other
models keep their normal placement. The reply reports eligibility in `cuda_opt_in` and the applied choice in
`question.inkling2_cuda`. A saved profile keeps its own settings.

A Qwen4 fit can report a runtime cap below the trained context. With a fixed token count,
`server.qwen4_extended_context: true` sets `RUNNER_QWEN4_CTX_CAP` to that count for both fit and start.
The controller checks the architecture, effective size, runtime cap and trained limit before starting.
This is experimental. Auto never raises the limit.

To allow a download at startup, first run `dojo-runner fit owner/repository:TAG --json`. Review the selection and
space needed. Set `model.source` to `"hub"`, `model.repo` to `"owner/repository"` and `model.tag` to the chosen tag.
Copy the full `result.question.revision` and `result.question.files` into `model.revision` and `model.files`.
Set `model.path` to null to use the download. An existing local path takes precedence. The controller refuses
to start a download that only passed a size check. A changed revision or file selection requires a new fit.
Runner can leave partial files in its cache. A digest match checks the download. Model signatures are checked
separately.

A start uses the newest installed Runner, else `runner` on the login shell's PATH; `version select` chooses another.
Runner 1.25.0 is the oldest it works with. With none chosen, none installed and none on the PATH, a start, a fit or
a cache listing copies in the Runner that Dojo's earlier Runner pane kept in `~/.dojo/runner/runner`, but only when
its bytes match a digest in `releases.json`. The copy goes into `versions/` and only the copy runs. A link, another
user's file or an unknown digest is never run, and `version list` says why.
Opening the Runner tab or previewing a local fit only identifies the earlier version. Choose
**Use earlier Runner** to copy it in and list the cached models without starting a server.

An installed file has to match the `SHA256SUMS` of its release. For the versions in `releases.json` it has to match
the digest there as well. `version list` shows which of the two a binary passed. `SHA256SUMS` alone shows a damaged
download, and not a release that was replaced.

A Runner that the Dojo app started stops when that app quits. When the app crashed, it stops after half a minute, and a
running turn may end first, for ten minutes at most. A Runner that the command line started goes on until it is stopped.

## Tests

```sh
cargo test
DOJO_TEST_RUNNER=/path/to/runner DOJO_TEST_MODEL=/path/to/model.gguf cargo test -- --include-ignored   # everything
```

The first leaves out three tests and lists them as ignored, each with what it needs: a real Runner 1.25.1, a model, or
the network (two releases of 36 MB each). With `--include-ignored` they run, and fail when something is missing. No test
installs or starts anything in a home that it did not make: it asks first. The tests in
`tests/process.rs` use ports 18200 to 18299 and 18390, so do not run them beside a supervisor that has work.
