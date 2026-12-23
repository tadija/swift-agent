# Running and maintaining SwiftAgent

## Inspect a run

Use `swag status` for the latest outcome, branch, commit candidate, token usage, archived audit snapshots, and diagnostic log path, and `swag logs [ITERATION_ID] [--tail N] [--checks]` to read per-iteration transcripts directly from the CLI (accepting full IDs or unique prefixes, and defaulting to the latest record). Pass `-C DIR` or `--workspace DIR` (before or after the command name) on any workspace command to target another directory without `cd`. Root-level `AUDIT.md` files created or removed during a session are automatically archived outside Git under `$XDG_DATA_HOME/swag/<repo-id>/archives/` (capturing initial, latest, and final pre-deletion copies). Use `swag squash --branch NAME [--into BASE] [--identity VALUE] [--harness NAME]` to atomically squash-merge a completed topic branch onto its base branch at any time (uses a deterministic commit message by default; pass `--harness NAME` to synthesize one from the final diff). Per-iteration JSON records and full per-iteration `.log` transcripts (`Record.logPath`) live under `$XDG_DATA_HOME/swag` (default `~/.local/share/swag`). Pass `--format json` to `status`, `history`, `doctor`, `harness`, `clean`, `squash`, `flow list`, `mission list`, `task list`, `schedule list`, or `schedule status` for machine-readable output. Pass `--verbose` to `swag run` to print each iteration's full commit message or local-delivery summary instead of only its subject, or `--stream` to stream live harness and native-provider output to stderr. After an interrupted publication, inspect the record and Git branch before attempting recovery.

Worktrees isolate proposed edits. Harnesses and verification commands run with your account's permissions by default; pass `--sandbox workspace`, `--sandbox strict`, or `--sandbox container` (or configure `workspace.sandbox`, `workspace.sandboxImage`, `workspace.sandboxWritablePaths`, `workspace.sandboxMemory`, and `workspace.sandboxCPUs`) for opt-in sandboxing: `workspace` confines writes to the active worktree, temp directories, and any configured `sandboxWritablePaths` (`sandbox-exec` on macOS, `bwrap` on Linux), `strict` adds a credential read denylist (e.g. `~/.ssh`, `~/.aws`, `~/.gnupg`), scrubs sensitive credential/token environment variables from checks and `run_command`, and denies network access on checks and native `run_command`, and `container` runs commands inside Docker, Podman, or Apple `container` using `workspace.sandboxImage` with `--cap-drop=ALL`, `--security-opt=no-new-privileges`, `--pids-limit 256`, optional `--memory`/`--cpus` limits, read-only linked `.git` mounts, and `--network none` on checks.

Each iteration starts a fresh agent with recent tasks, failures and changed paths from the target branch. SwiftAgent stops after two consecutive empty attempts, three consecutive failures, cancellation, timeout, or an error that needs attention. Running again uses the selected delivery and branch; local delivery defaults to the current branch. Specialized products may choose a default commit branch. To use a different target, pass `--branch`; see recovery below for branch ownership checks.

`swag doctor` checks that the workspace, resolved mission, verification configuration,
and selected harness are usable. Pass `swag doctor --check` to execute the resolved
baseline and verification commands against the workspace. Without `--check`, it does
not run project checks or verify harness authentication. When no mission is configured,
`swag doctor` still reports workspace, harness, and check readiness alongside a
missing-mission warning (invalid configured missions still fail).

## Overnight operation

```sh
swag run --count 100 --until 04:00
swag run --count 100 --duration 4h
swag stop
swag history --limit 20
swag logs --tail 50
swag history --prune 100
swag clean --dry-run
swag doctor --check
```

Time windows cap active work as well as iteration starts; the smaller of the
iteration timeout and remaining window applies. Cleanup and process termination
may take additional time. A window expiring before the first iteration is a normal
successful stop, reported separately from cancellation. Completion output counts
iterations, accepted changes, and failed attempts. `--until` uses the next local HH:MM, advancing missing
DST times and choosing the first repeated time. Use one window flag per run.
A window does not change the default one-iteration count; supply `--count` for
repeated work. SIGINT, SIGTERM and `stop` terminate process groups with a bounded
TERM grace period before KILL. Repository locks cover all branches and linked
worktrees, including runs using different data directories; kernel locks release
on process exit and require no stale PID deletion.

Normalized monetary cost budgets remain unavailable because adapters do not expose reliable pricing data, but `limits.maxTokens` caps cumulative session tokens (`inputTokens + outputTokens`) across native providers (`ollama`, `openai`, `anthropic`, `gemini`) and CLI harnesses that report usage (with cached prompt tokens tracked separately for visibility), stopping cleanly with `token_budget`. Combine it with count and time bounds.

## Recurring schedules

```sh
swag schedule add --at 00:00 --duration 4h
swag schedule add --at 02:00 --days weekdays --duration 2h --mission documentation --count 5 --delivery git
swag schedule add --at 03:00 --days sun --duration 4h --flow audit --delivery git
swag schedule list
swag schedule install ID
swag schedule status [ID]
swag schedule logs ID --tail 50
swag schedule uninstall ID
```

Definitions and executable wrappers live in `$XDG_DATA_HOME/swag/schedules`.
Creation prepares files without enabling a service. `schedule add` accepts optional
`--days` (e.g. `weekdays`, `weekends`, `mon-fri`, `mon,wed,fri`), `--mission`, `--flow`,
`--count`, `--mode`, `--delivery`, `--action`, `--forge`, `--branch`, `--base`, `--harness`,
`--reviewer`, `--sandbox`, `--instructions`, `--yolo`, `--skip-checks`, and `--env-file` flags.
API keys are never embedded in generated wrapper scripts; instead, wrappers source `--env-file`
(or `$XDG_CONFIG_HOME/swag/env` if present) at execution time. The wrapper captures the
repository and executable paths, honors the configured `limits.maxIterations` (default 1) and uses the current
repository configuration at execution time. Keep the installed SwiftAgent executable at
a stable absolute path. Native services need the harness executable on their PATH
and existing noninteractive authentication. Test the generated `.sh` manually
before enabling overnight execution.

Use `swag schedule install ID` to install and activate the native `launchd` (macOS) or `systemd --user` (Linux) timer, `swag schedule status [ID]` to inspect whether timers are active and when they last ran, `swag schedule logs ID [--tail N]` to inspect recent stdout/stderr log output, and `swag schedule uninstall ID` to deactivate and unload a timer. You can also manage the generated files manually:

On macOS, enable the generated plist with:

```sh
launchctl bootstrap "gui/$(id -u)" /absolute/path/to/ID.plist
# Disable before removing:
launchctl bootout "gui/$(id -u)" /absolute/path/to/ID.plist
```

On Linux, copy the generated `swag-ID.service` and `swag-ID.timer` into
`~/.config/systemd/user`, then:

```sh
systemctl --user daemon-reload
systemctl --user enable --now swag-ID.timer
# Disable before removing:
systemctl --user disable --now swag-ID.timer
```

Use `swag schedule remove ID` to delete the definition, wrapper, and native service files (automatically unloading any active `launchd` or `systemd --user` timer first).
Where no user service manager is available, run the wrapper from your existing
scheduler. Schedules use host local time; the creation timezone is recorded for
reference. Native launchd/systemd DST and sleeping-host behavior applies; missed
runs are not explicitly replayed. Concurrent invocations fail safely on the
repository lock. User services require a logged-in user (or systemd lingering).

## Recovery and troubleshooting

After a crash, the next run acquires the repository lock and reconciles the latest
running record. If its candidate SHA equals the target ref, it records the commit
and restores branch ownership; otherwise it marks the attempt interrupted.
Unpublished candidates are never automatically published. Abandoned worktrees
remain in the repository's data directory for inspection and copying partial work.
Use `git worktree list`, inspect the relevant `worktree-ID` / `verify-ID`, then
run `swag clean --dry-run` / `swag clean` (or `git worktree remove`) when their contents
are no longer needed. `swag clean` refuses to run while an active session holds the workspace lock and preserves retained `checkout-ID` worktrees and history records. Configure `limits.maxHistoryRecords` to auto-prune older history records and logs after each iteration. Never delete the data directory to bypass branch ownership checks.

Explicit branch selection authorizes continuing an existing branch from its tip:

```sh
swag run --harness claude --branch develop --delivery git
```

`--force` remains available to adopt an application's implicit default branch
when ownership or ancestry checks would otherwise reject it. It does not reset
history or bypass concurrent-ref and checkout guards. Explicit `--branch` selects
an existing user branch without requiring `--force`; checked-out targets are
fast-forwarded only when unrelated edits can be preserved.

Local changes remain in the selected checkout; use `Record.checkout` or CLI
output to locate retained `checkout-ID` worktrees for other branches. Push and PR
modes preserve a committed result on delivery failure. Retry using the recorded
branch; PR delivery reuses an open PR for that head/base. See
[delivery options](Configuration.md#delivery-and-branches).

Normal rejected attempts discard their isolated
changes after saving bounded diagnostics, as required by the verification contract.

History JSON records retain bounded harness summaries and check outputs, IDs,
SHAs, paths, token usage, timings, and a pointer to the per-iteration `.log` file (`logPath`), indexed in `index.json` (updated on iteration creation, finalization, and pruning; read-only during `status` and `history` queries) for fast `recent` and `history --limit N`
queries. Records and their `.log` files are retained until pruned with `swag history --prune N` (which preserves
the latest record and any active `"running"` record); native
schedule output logs should be rotated by the operator. They may contain sensitive
repository output. Older records remain readable without rewriting stored files:
timestamps are encoded as ISO-8601 across `latest.json`, `<id>.json`,
`index.json`, and `flow.json` while legacy numeric Foundation timestamps
continue to decode cleanly, missing or null session IDs use the record ID,
harness names use `unknown`, terminal flags use `false`, and phase timings use
an empty dictionary. Invalid field types and missing required record
identity/outcome fields still fail decoding.
No dashboard, database or background SwiftAgent daemon is required.

Cancellation and timeout preserve dirty implementation worktrees. The iteration
record includes the path when Git refuses to remove one.

## Multiple specialized agents

Locks and stop markers use the agent's state namespace inside Git's common
directory. Linked worktrees and alternate data directories cannot bypass the
same-agent lock. Different agents have separate history and cancellation files;
run them sequentially against one repository because concurrent publication can
fail ref-integrity guards.

`swag update` builds the configured trusted source and atomically replaces
the installed executable. It is available to specialized products through optional
CLI source update configuration. See [source updates](SourceUpdates.md) for source
selection, managed installation restrictions, cancellation and failure guarantees.
You can also update a checkout, build with `swift build -c release --product swag`,
and copy `.build/release/swag` to your installation directory.

## Ordinary workspaces and IO

Status, history, schedules, deadlines, saturation, and cancellation also work in
ordinary directories. Locks and stop markers are kept outside ordinary workspace
content; Git workspaces continue using Git's common directory across worktrees.
Standard ordinary execution is direct: failed iterations can leave edits, and
interrupted work is not automatically rolled back. IO stages proposals and keeps
accepted output until verification succeeds. Process crashes during output
replacement may require inspecting the adjacent `.swag-previous-*` directory.
Avoid concurrent output writers. Use Git for history, stronger isolation, and recovery.

Finite missions stop successfully with `completed` after verification and result
acceptance. This differs from no-candidate saturation, failures, cancellation, and
execution limits. A new invocation starts a new session and resets harness rotation
to its first slot; completion is not a persistent scheduling disable flag. Scheduled
runs reevaluate the mission and can complete again without changes. Finite missions
still obey all configured execution bounds while their objective remains unfinished.


## Review and task recovery

Independent review rejection/failure counts toward consecutive failures. Direct
ordinary standard/tasks runs can retain executor edits after rejection; inspect
them before retrying. Reviewer changes stay in a disposable copy and are not delivered.

An active task remains in `tasks/wip/` after an interrupted or exhausted run.
Use `swag task list` to inspect queue state, `swag task retry` to move an active task
back to pending, `swag task skip` to move it to `tasks/skipped/`, or `swag task add`
to queue a new numbered task. Restart with the same invocation workspace and delivery settings to resume an active task.
If push/PR failed, the existing publication retry path can deliver the retained
commit before the task finishes. A terminal `task_transition_failed` means delivery
may already have succeeded: inspect the active task and destination collision,
then rerun to verify completion. Never overwrite a done file to hide a collision.
See [workflows](Workflows.md) for queue locks, filesystem state, and JSONL events.

## Shell completions

Generate shell completion scripts for `zsh`, `bash`, or `fish`:

```sh
swag completion zsh > "${fpath[1]}/_swag"
swag completion bash > ~/.local/share/bash-completion/completions/swag
swag completion fish > ~/.config/fish/completions/swag.fish
```

Generated scripts cover all subcommands, short flags (`-C`, `-m`), option value choices, and dynamic workspace/user/bundled mission and flow name completion (honoring `-C` / `--workspace`, with static bundled fallbacks when invoked outside a workspace).
