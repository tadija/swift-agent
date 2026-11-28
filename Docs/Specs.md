# Repository agent engine and CLI specification

SwiftAgent is a harness-agnostic Swift framework for autonomous, iterative
repository agents. It supplies mechanism; each application supplies its mission.
The engine is independent of CLI parsing and particular applications.

## Iteration contract

1. Validate configuration and resolve the session's Markdown mission.
2. Acquire the agent's repository lock across linked worktrees and data roots.
3. Reconcile interrupted history with the target ref; never publish abandoned candidates.
4. Resolve delivery mode and branch. Explicit branch selection permits existing
   user branches; implicit application branches retain ownership/ancestry guards.
5. Create an isolated detached worktree and capture baseline check results.
6. Invoke a fresh harness with the execution contract, mission, guidance, and
   bounded branch history. The harness must not commit, push, or change refs.
7. Stage and inspect the candidate. Enforce protected paths, file/diff limits,
   binary/symlink/submodule restrictions, secret heuristics, and ref integrity.
8. Run final verification on the exact proposed tree in another fresh worktree.
   Checks must succeed and leave that tree unchanged. Harness build artifacts
   are not shared with final verification.
9. Apply verified changes without staging in local mode, or create at most one
   commit and advance the target from its expected prior ref. Push/PR modes then
   publish the branch remotely. Never publish rejected or failed candidates.
10. Persist outcomes, paths, checks, timings, diagnostics, and commit provenance.

The default is local changes on the current branch. Local mode snapshots existing
file edits with a temporary index and checks for concurrent changes before applying
the candidate patch; it leaves the user's index untouched. Other local branches
use existing or retained worktrees. Commit modes exclude existing edits from the
candidate and fast-forward checked-out targets only when Git can preserve them.
Explicit push and PR modes use non-forced pushes to origin; PR mode creates or
reuses a GitHub PR through authenticated `gh`. `--force` never resets history or
bypasses concurrent-ref/checkout guards.

## Sessions and operations

Count, per-iteration timeout, duration/local deadline, consecutive failure, and
consecutive no-candidate bounds stop work. Cancellation terminates process groups
with a bounded TERM grace period followed by KILL. Dirty implementation worktrees
are preserved on cancellation/timeouts; interrupted candidates require inspection.
A fresh harness starts each iteration. Reliable normalized monetary budgets are
unavailable. Scheduling generates wrappers and native service definitions without
enabling them. History uses atomic JSON files and requires no daemon or database.

Outcomes: `changed`, `committed`, `pushed`, `pr_opened`, `no_candidate`, `rejected`, `verification_failed`,
`harness_failed`, `timed_out`, `cancelled`, `interrupted`.

## Mission and security boundary

Definitions provide name, executable, optional mission, commit identity, namespaces,
and no-candidate limit, default delivery mode, and default branch. CLI prompt > repository prompt > global prompt > definition
mission. A generic run requires an explicit mission; blank/invalid files fail.
The engine contract cannot be overridden by mission or project instructions.

Worktrees isolate Git contents, not account privileges. Harnesses, Ollama shell
tools, and checks can execute arbitrary commands. Use trusted projects or an OS
sandbox. Protected paths and diff heuristics are conservative mechanical checks,
not proof of semantic correctness or a filesystem sandbox.

## Public surface and implementation constraints

[API](API.md) defines library integration and process-wide cooperative cancellation
limitations. The public API is synchronous. Run one session per embedding
process; run different agent processes sequentially against one repository.
[Configuration](Configuration.md) owns the shared schema and harness mappings.
[Operations](Operations.md) owns deadlines, scheduling, recovery, and retention.
[Build tooling](BuildTooling.md) owns product declarations, generated APIs, build
identity, and embedding guarantees. Build-time metadata and runtime configuration
remain separate; the entry point maps product defaults into `AgentDefinition`,
and runtime overrides retain precedence. The generic executable has no default mission.

The CLI exposes init, run, config, status, history, stop, doctor, harnesses,
schedule, and an optional source updater owned by SwiftAgentCLI. Source updates
are explicitly opted into through typed CLI configuration; optional product metadata provides plain
repository/reference data. The core runtime and the build plugin
perform no updates. See [source update specification](SourceUpdates.md).

macOS 13+ and Linux use Swift 6.4+ with no external package dependencies. No hosted
services, universal workflow framework, multi-agent orchestration, or GUI are part
of this package. Generic improvements and regressions belong here; specialized
missions and product-specific behavior belong to their downstream repositories.

## Agent project scaffolding

The generic CLI can generate specialized agent packages with `swift-agent init`.
Scaffolding is opt-in for CLI consumers; specialized products retain runtime
configuration creation without exposing project generation. Generation must be
atomic, refuse existing destinations, and perform no builds or Git operations.
See [build tooling](BuildTooling.md#agent-project-scaffolding) for the interface,
templates, defaults, and generation guarantees.
