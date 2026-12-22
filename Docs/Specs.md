# SwiftAgent workspace engine and CLI specification

SwiftAgent is a harness-agnostic Swift framework for autonomous, iterative
workspace-based agents. It supplies mechanism; each application supplies its mission.
The engine is independent of CLI parsing and particular applications.

## Execution model

Mission, task queue (`--tasks`), or flow defines the assignment. Workspace mode (`standard` by default, or `io`)
and delivery (`local` by default or `git`) are independent. Git actions are `commit`
(default), `push`, `pr`, and `squash`. Configuration encodes delivery and Git action
separately.

A workspace automatically detects Git capabilities. Ordinary directories run
standard missions directly without initializing Git. Lightweight file fingerprints
track outcomes, generate bounded unified diffs for validation and independent review,
and enforce standard patch guards (protected paths, binary changes, file/patch-size limits,
secret scanning, and strict verification guard); failed, cancelled, or rejected iterations
can still leave filesystem changes. There are no filesystem snapshots, comprehensive rollback, or conflict
synchronization. Git delivery fails early outside a valid committed repository,
before CLI harness discovery. Branch/base settings require Git.

IO stages optional `input/` and existing `output/`, supports regular binary files
and nested directories, rejects input mutations, and discards intermediate files.
Only output enters the candidate. Accepted output is reused in later iterations.
Ordinary IO verifies its proposal before replacing output; Git IO uses the same
worktree verification and publication path as standard Git workspaces. Output
replacement uses lightweight staging, not a transactional filesystem. Relative
nonoverlapping path overrides are supported; symlinks and special files are
unsupported. Arbitrary shell commands are not sandboxed. IO explicitly stages output,
including ignored artifact files. Input need not be tracked. Use Git for stronger
isolation and recovery.

All combinations share harnesses, mission handling, bounded sessions, saturation,
scheduling, cancellation, checks, history, and reporting. Filesystem execution and
Git publication supply backend-specific mechanics within the common Runner.
No assignment is required to contain code or tests; checks can validate artifacts.
Ordinary standard workspaces detect Swift packages; otherwise checks default to none.
IO defaults to no checks unless configured.
Standard Git workspaces also detect Swift packages. The CLI warns when verification
is unconfigured and no automatic checks apply; explicit `[]` suppresses the warning.

## Git iteration contract

1. Validate configuration and resolve the session's Markdown mission.
2. Acquire the agent's repository lock across linked worktrees and data roots.
3. Reconcile interrupted history with the target ref; never publish abandoned candidates.
4. Resolve delivery and branch. Explicit branch selection permits existing
   user branches; implicit application branches retain ownership/ancestry guards.
5. Create an isolated detached worktree and capture baseline check results.
6. Invoke a fresh harness with the execution contract, mission, guidance, and
   bounded branch history. The harness must not commit, push, or change refs.
7. Stage and inspect the candidate. Enforce configured protected paths, file limits,
   symlink/submodule restrictions and ref integrity. Standard mode additionally
   enforces binary/diff/secret heuristics; IO permits arbitrary output artifacts
   while still rejecting `.env` outputs and scanning UTF-8 text outputs for secrets.
8. Run final verification on the exact proposed tree in another fresh worktree.
   Checks must succeed and leave that tree unchanged. Harness build artifacts
   are not shared with final verification.
9. If configured, independently evaluate a disposable copy of the verified candidate.
   Reviewer edits invalidate evaluation; rejection or failure prevents delivery.
10. Apply verified changes without staging in local delivery, or create at most one
    commit and advance the target from its expected prior ref. Push/PR actions then
    publish the branch remotely; `squash` commits verified attempts on a topic branch
    and atomically squashes the final tree onto `git.base` upon mission completion.
    Never publish rejected or failed candidates.
11. Persist outcomes, paths, checks, timings, diagnostics, and commit provenance.

The default is local changes on the current branch. Local delivery snapshots existing
file edits with a temporary index and checks for concurrent changes before applying
the candidate patch; it leaves the user's index untouched. Other local branches
use existing or retained worktrees. Git delivery excludes existing edits from the
candidate and fast-forward checked-out targets only when Git can preserve them.
Explicit push and PR actions use non-forced pushes to origin; PR delivery creates or
reuses a GitHub PR (`gh`) or GitLab MR (`glab`) selected via `git.forge` (`auto`, `github`, `gitlab`). `--force` never resets history or
bypasses concurrent-ref/checkout guards.

## Sessions and operations

Count, per-iteration timeout, duration/local deadline, cumulative session token budget (`limits.maxTokens`), consecutive failure, and
consecutive no-candidate bounds stop work. Cancellation terminates process groups
with a bounded TERM grace period followed by KILL. Dirty implementation worktrees
are preserved on cancellation/timeouts; interrupted candidates require inspection.
A fresh harness starts each iteration. Reliable normalized monetary budgets are
unavailable. A window expiring during setup before any iteration exits successfully;
cancellation uses exit status 130. Completion summaries report iteration/change/failure
counts and announce consecutive-stop limits only when reached. Scheduling generates wrappers and native service definitions without
enabling them. History uses atomic JSON files and requires no daemon or database.

Outcomes: `changed`, `committed`, `pushed`, `pr_opened`, `no_candidate`, `rejected`, `verification_failed`,
`harness_failed`, `review_rejected`, `review_failed`, `task_transition_failed`,
`timed_out`, `cancelled`, `interrupted`, `completed`.

## Mission and security boundary

Definitions provide name, executable, optional mission, commit identity, namespaces,
and no-candidate limit, default delivery, and default branch. Mission text uses
configured prompt > named workspace/user/bundled mission > definition mission; configuration layers
are CLI > repository > global > product defaults. A generic run requires an explicit
mission; blank/invalid files fail.
The engine contract cannot be overridden by mission or project instructions.

Worktrees isolate Git contents, not account privileges. Harnesses, native Ollama/OpenAI/Anthropic/Gemini shell
tools, and checks can execute arbitrary commands. Pass `--sandbox workspace`, `--sandbox strict`, or `--sandbox container` (or configure
`workspace.sandbox` and `workspace.sandboxImage`) for opt-in OS write confinement, credential read denylist + network denial,
or Docker/Podman/Apple `container` isolation, or run inside an external VM. Under `workspace` and `strict`, OS write confinement applies to CLI harnesses, checks, and native `run_command`; `strict` additionally denies reads of sensitive credential paths across all wrapped subprocesses, while sensitive environment variable scrubbing and network denial apply to baseline/verification checks and native `run_command` (external CLI harnesses retain host environment variables and network access so they can authenticate to their model providers). Under `container`, checks and native `run_command` run with `--network none` while CLI harnesses retain container network access and receive only variables explicitly listed in `workspace.sandboxEnv`. Protected paths and diff heuristics are conservative mechanical checks,
not proof of semantic correctness.

## Public surface and implementation constraints

[API](API.md) defines typed run requests, independent session handles, native `async/await`
execution and adapters, asynchronous events, and cooperative cancellation. RunResult carries the
session identifier, records and a typed stop reason, including when no iteration started. Concurrent
sessions use independent workspaces and retain repository and task queue locks.
[Configuration](Configuration.md) owns the shared schema and harness mappings.
[Operations](Operations.md) owns deadlines, scheduling, recovery, and retention.
[Build tooling](BuildTooling.md) owns product declarations, generated APIs, build
identity, and embedding guarantees. Build-time metadata and runtime configuration
remain separate; the entry point maps product defaults into `AgentDefinition`,
and runtime overrides retain precedence. The generic executable has no default mission.

The CLI exposes init, run, flow, squash, config, status, history, logs, stop, doctor, mission, task, harness,
schedule, clean, completion, and an optional source updater owned by SwiftAgentKit. `doctor` validates
the resolved mission and configuration before probing the
harness; without `--check`, it does not run checks or verify authentication (`doctor --check`
executes resolved baseline and verification commands). Configuration diagnostics
identify source files and unknown setting names at every nesting level. Relative/empty XDG base directories
are ignored. Repository lock files must not be followed through symlinks. Source updates
are explicitly opted into through typed CLI configuration; optional product metadata provides plain
repository/reference data. The core runtime and the build plugin
perform no updates. See [source update specification](SourceUpdates.md).

macOS 15+ and Linux use Swift 6.1+ with no external package dependencies. No hosted
services, universal workflow framework, multi-agent orchestration, or GUI are part
of this package. Generic improvements and regressions belong here; specialized
missions and product-specific behavior belong to their downstream repositories.

## Agent project scaffolding

The generic CLI can generate specialized agent packages with `swag init`.
Scaffolding is opt-in for CLI consumers; specialized products retain runtime
configuration creation without exposing project generation. Generation must be
atomic, refuse existing destinations, and perform no builds or Git operations.
See [build tooling](BuildTooling.md#agent-project-scaffolding) for the interface,
templates, defaults, and generation guarantees.

Bundled missions, ordered sequential harness rotation, and finite completion follow
[Configuration](Configuration.md#reusable-missions-rotation-and-completion). All use
the same iteration engine and acceptance checks; no execution strategy is added.


## Mission discovery, independent review, events, and tasks

[Mission discovery](Missions.md#personal-mission-discovery) uses direct regular
Markdown files under `missions/` in the invocation workspace and
`$XDG_CONFIG_HOME/<namespace>/missions` globally. Workspace directory discovery accepts any case and an optional leading dot for
`missions`, `flows`, `tasks`, `input`, and `output`; multiple matching variants are errors.
Nondefault runtime path overrides select exact paths. The missions directory
is shared across products in the workspace. Workspace names shadow user names,
which shadow bundled names. Explicit prompt files and embedded fallback missions
remain supported. Discovered missions never inherit shadowed bundled criteria, though workspace/user missions and explicit prompt files may declare optional YAML frontmatter (`summary`, `completion`, `mode`).
Session resolution freezes both selected mission text and criteria.

[Workflows](Workflows.md) defines optional independent review, the versioned JSONL
event schema, and tasks lifecycle semantics. Review follows deterministic checks,
is independent of executor rotation, and requires an explicit verdict and reasoning.
History stores reviewer identity/outcome/reason and the active task path with
optional fields. Review failure/rejection consumes an attempt
and counts toward failure limits; cancellation/timeout stops the session.

`tasks` treats each direct Markdown file as a finite workspace assignment, claims
in filename order, resumes a single active file, and retains unfinished tasks across
runs. Tasks use the selected mission as reusable guidance, or task-only guidance
when no mission exists. Limits apply to the whole run. A task is completed only
after verified finite completion and successful required delivery. Task lifecycle
moves remain unstaged filesystem control state in the invocation workspace; they
are excluded from isolated candidate changes. Failed final moves are terminal,
retain active work, and never overwrite existing done files. Queue locking is
filesystem-based and independent of product state namespaces.

Structured output is opt-in; default terminal behavior and exit codes remain.
Events contain identifiers, lifecycle state, and check counts, not model output,
commands, prompts, configuration values, or review reasoning. Existing history
remains the diagnostic record; no telemetry or separate artifact store is added.

Multi-stage flows (`Flow`, `Flows`, `Runner.executeFlow`) chain ordered bounded
stages over a shared working branch with per-stage missions or inline prompts,
modes, harnesses, reviewers, and iteration limits, optionally finishing with
atomic `squash`, `push`, or `pr` delivery once every stage succeeds; see
[multi-stage flows](Workflows.md#multi-stage-flows).
