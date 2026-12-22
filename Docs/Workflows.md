# Review, events, and tasks

These capabilities use the existing Runner, verification, history, and delivery
mechanisms. They are optional; standard and IO runs retain their defaults.

## Independent review

```sh
swag run --mission documentation --harness codex --reviewer claude --count 3
```

`reviewer` selects one reviewer independently of `executor`.
The reviewer is detected before execution and does not consume rotation slots.
It runs after all configured final verification commands pass, before delivery.
No-candidate attempts are not reviewed unless they claim finite completion.
`--skip-checks` still explicitly skips project commands; review never substitutes
for configured deterministic verification.

Choose a reviewer that supports running in an ordinary directory; use a custom
reviewer command when its CLI requires additional flags. The engine does not
initialize Git metadata in the evaluation copy.

The reviewer receives the mission and completion criteria, executor report,
changed paths/diff (unified diff capped at 100,000 characters in both Git and ordinary-directory workspaces), verification commands
and their results (each output capped at 8,000 characters), and delivery/mode/task
context. It reads a disposable filesystem copy of the verified candidate, without
Git metadata, build directories, or symlinks. It must return only:

```json
{"accepted": true, "reason": "The candidate fulfills the mission and checks pass."}
```

A false verdict yields `review_rejected`. A process failure, malformed response,
empty reasoning, or reviewer workspace modification yields `review_failed`.
Both count toward the existing consecutive failure limit and never deliver the
candidate. Cancellation and timeout retain their existing outcomes. Reviewer
reasoning and harness identity are stored in `Record.review`, displayed in run
and status output, and summarized in history. Explicit reviewer adapters can also
be injected through the Runner API.

For a custom reviewer, declare the command in `tools` and select it by name in `reviewer`:

```json
{
  "reviewer": "my-reviewer",
  "tools": {
    "my-reviewer": ["my-reviewer", "--read-only", "{prompt}"]
  }
}
```

Reviewers reuse the usual harness and provider settings without adapter-specific rewrites;
use `harnessArgs["reviewer"]` in configuration to pass reviewer-specific CLI flags or a
different model (e.g. `{"reviewer": ["--model", "claude-opus-4-5"]}` works for both CLI
and native HTTP reviewers). Reviewer selection uses
normal permission mode, independently of an executor's `--yolo` flag. Reusing a
harness name is allowed; review is a separate invocation, not a conversation.

A disposable copy prevents reviewer edits from entering accepted deliverables;
it is not an OS sandbox. Harnesses still run with the account's permissions.
Ordinary standard/tasks execution runs directly: rejection cannot roll back the
executor's edits. Git and IO proposals remain isolated until accepted delivery.
Review is a model judgment, not a correctness guarantee.

## Configure rotation and review

Review is optional and complements verification. Save shared run settings in
`swag.json` (or the specialized product's configuration file):

```json
{
  "mission": {
    "name": "documentation"
  },
  "executor": ["codex", "claude"],
  "reviewer": "claude",
  "limits": {
    "maxIterations": 6
  },
  "verification": ["python3 -m unittest discover -s tests"]
}
```

Use checks appropriate to the workspace. A product with an embedded mission can
omit `mission.name` to keep its default assignment. The executor rotates while the
reviewer stays fixed. CLI options override saved values; for example,
`--harness codex` replaces the configured rotation for one run. Each invocation
of an executor or reviewer starts a fresh conversation.

## JSON Lines output

```sh
swag run --mission documentation --format jsonl > events.jsonl
```

Text output (`--format text`) is the default. `--format jsonl` writes only one JSON object per line
to stdout; progress and diagnostics use stderr. Harness output, prompts, check
commands/output, configuration values, and reviewer reasoning are excluded from
events. Existing history retains diagnostics under the existing retention policy.
Workspace paths and task filenames are included, so treat the event stream as
local operational data.

Every event has `schemaVersion: 2`, `type`, ISO-8601 `timestamp`, `sessionID`, and
`workspace`. Iteration events also have `iterationID`, `branch`, `harness`, `delivery`,
`mode`, optional `gitAction`, `outcome`, `terminal`, `checkCount`, `failedCheckCount`, `baselineCheckCount`, and `failedBaselineCheckCount`; `phase`, `taskPath`, and `usage` (for native providers and CLI harnesses reporting token counts)
appear when applicable. Optional fields are omitted rather than encoded as null.
Inspection and operational commands (`status`, `history`, `doctor`, `harness`, `mission list`, `flow list`, `task list`, `schedule list`, `schedule status`, `clean`, `squash`) also accept `--format json` for scriptable JSON output.
Consumers should ignore unknown fields and event types.

| Event | Meaning |
| --- | --- |
| `run_started`, `run_finished` | Session boundary; final outcome or termination reason |
| `iteration_started`, `iteration_finished` | Recorded attempt boundary |
| `phase_started` | Existing Setup/Baseline/Harness/Review/Verification/Publication/Cleanup phase |
| `harness_started`, `harness_finished` | Executor invocation |
| `baseline_check_finished`, `verification_check_finished` | A recorded check finished; cumulative counts |
| `verification_started`, `verification_finished` | Final deterministic checks |
| `review_started`, `review_finished` | Optional independent evaluation; verdict in outcome |
| `delivery_finished` | Local or Git delivery succeeded, including accepted unchanged results |
| `squashed` | Topic branch atomically squashed onto `git.base` on mission completion |
| `mission_completed` | Verified finite completion, after required delivery |
| `task_claimed`, `task_resumed`, `task_completed` | Engine-owned queue transitions |
| `failure` | Failed iteration or run setup; details remain on stderr/in history |

Phases skipped for an empty check list need not emit a start event. A failure may
end a phase without a corresponding operation-finished event; use
`iteration_finished`/`run_finished` and outcome as the authoritative boundary.
Setup errors before a session starts emit a CLI `failure` with a generated session
ID. Library callbacks begin once session setup and harness detection succeed.
JSONL uses the same exit codes as text output; an empty task queue succeeds.

## Tasks mode

Set `"tasks": { "enabled": true }` in `swag.json` (see [swag-complete.json](Examples/swag-complete.json)) or pass `--tasks` on the CLI, and
adapt verification commands to your project. Add Markdown assignments to
the queue:

```text
tasks/
    001-first-task.md
    002-second-task.md
    wip/
    done/
```

```sh
swag run --tasks --count 10
swag run --tasks --delivery git --action push --count 10
swag run --tasks --mode io --count 10
```

Reports are enabled by default. Set `"tasks": {"generateReports": false}` in `swag.json`
to disable both per-task reports and `tasks-report.md`. Existing reports are left
untouched, and report templates are not loaded when reporting is disabled.
Task execution, lifecycle moves, and execution history still work normally.

With reports enabled, each attempted task gets `<task-filename-without-extension>-report.md`
in the queue root, with its latest outcome, executor explanation, verification, and Git
message (a proposal in local delivery), plus commit IDs when created. Reports refresh on
resumption and preserve attempt counts and commit SHAs across resumed sessions back to the
start of the active task. `tasks-report.md` summarizes
all pending, active, and completed assignments, plus skipped ones once any exist, with
links to available reports, including when a run ends at its iteration limit. Reports
remain unstaged alongside queue moves.
`tasks-report.md`, all `*-report.md` filenames, and `task-report-template.md` are
reserved and never executed.

### Task report template

Place `task-report-template.md` in the selected queue root (including hidden or
custom queue directories) to override per-task report formatting. Without it,
SwiftAgent uses its built-in Markdown template. The template is loaded once before
the run; blank, invalid UTF-8, nonregular, symlinked, or unknown-placeholder templates
fail before tasks execute. `tasks-report.md` retains the built-in directory summary.

```markdown
# {{task_id}} report
Outcome: {{outcome}} (Attempts: {{attempts}}.)

{{summary}}

## Verification
{{verification}}

## Git message{{git_message_kind}}
{{git_message}}

{{commits}}
{{detail}}
```

Placeholders are optional and use the exact spelling above. `task_id` is the task
filename without `.md`; `git_message_kind` is ` proposal` when no commit was created
in the current session, otherwise empty. `commits` lists commit IDs or explains
that none were created; `detail` contains an error detail when available. Substitution
is literal and runs once, so executor text containing placeholders is preserved.

Each other direct `.md` file is a finite assignment against the workspace. Files are
claimed in case-sensitive filename order. The engine moves one file to `wip/`
before invoking a harness; an existing active task is resumed first. Multiple
active Markdown files are an error. Other files and subdirectories are ignored.
Blank/invalid UTF-8 files and nonregular Markdown entries fail rather than execute.

The selected/embedded mission provides reusable guidance; the task supplies the
concrete assignment. No separate mission is required for generic task runs. Task
completion uses the existing exact completion marker, final verification, review
when configured, and acceptance gates. Tasks inherit standard workspace change
protections and automatic Swift checks. Other workspaces warn when
verification is unset; configure commands or explicit `[]`, as with standard mode.

One task can span several iterations and invocations. `--count` is the maximum
attempts for the entire run, not per task. Duration, failure, and saturation limits
also apply across the run. Completing a task resets the no-candidate streak.
Completion advances to the next task if budget remains. An empty queue stops
successfully. Every attempt records its `taskPath` separately from the executor's
summary. Prompt preview shows reusable mission guidance; active task content is
added when a run claims or resumes a task.

A task moves to `done/` only after verified completion and successful required
delivery, including push/PR. Failed checks, rejection, cancellation, interruption,
and exhausted limits leave it in `wip/`. If delivery succeeds but the final move
fails, history records terminal `task_transition_failed`; the active task remains
for inspection and a later run can verify completion again. An interrupted run
can likewise reevaluate already-delivered work without manufacturing changes.

Task lifecycle files stay in the **invocation workspace** in every delivery.
Their moves are filesystem control state, left unstaged for the user to track;
they are not automatically committed or pushed with candidate changes. This keeps
queue transitions separate from branch/worktree publication and avoids marking a
task done before remote delivery succeeds. Do not move the same queue between
linked worktrees during a run. Candidate changes to the queue are protected.

The default queue discovers `tasks/` case-insensitively, with an optional leading
dot, so `Tasks/`, `.tasks/`, and `.TASKS/` work too. The existing spelling is used
for lifecycle moves, events, history, reports, and protected paths. If no match exists,
`tasks/` is created. Multiple variants produce an ambiguity error.
A nondefault `tasks.dir` selects an exact relative queue path without discovery. The engine rejects
traversal, symlink paths, multiple active files, and destination overwrites. An
exclusive queue lock serializes cooperating products/data roots sharing that
physical queue. The hidden `.swag-tasks.lock` file is persistent and can be
ignored by Git. Locks are released by the OS after interruption. Task lifecycle
operations do not replace OS isolation or protect against arbitrary shell commands
and concurrent manual edits; avoid editing an active queue. Ordinary direct runs
can leave rejected executor edits behind. Use `swag task` to inspect and manage
the queue safely:

```sh
swag task list
swag task add "Fix edge case in parser" --body "Handle empty lines cleanly."
swag task retry
swag task skip
```

## Multi-stage flows

Flows chain multiple bounded stages into one repeatable pipeline, holding a single continuous repository lock across every stage and final Git delivery (`squash`, `push`, or `pr`) while persisting lightweight stage checkpoints (`flow.json`) for inspection and `--resume` recovery:

```sh
swag flow list
swag flow status
swag flow audit > flows/my-audit.json
swag run --flow audit --branch feature/next --base main
swag run --flow audit --branch feature/next --base main --count 40
swag run --flow audit --stage refine --branch feature/next --base main
swag run --flow audit --resume
swag run --resume
swag run --flow plan-and-build --branch feature/csv --base main --instructions "Add CSV export with tests."
swag run --flow flows/my-audit.json --branch feature/next --base main
```

### Flow checkpoints, `--resume`, and `--stage`

Each flow run writes its checkpoint (`flow.json` inside the repository state directory) as stages start, complete, fail, or finalize. Use `swag flow status` (or `swag flow status --format json`, plus the summary shown by `swag status`) to inspect completed, failed, and pending stages, active branch/base, and final delivery state. If a flow stops on a late stage or fails during final `squash`/`push`/`pr` delivery, pass `--resume` (`swag run --flow NAME --resume`, or `swag run --resume` to automatically pick up the saved incomplete flow) to skip already-completed stages, reuse the recorded working branch/base, and finish remaining stages and delivery. Completed flows or flows whose stage list changed must be started fresh without `--resume`. To jump directly into a specific stage without a saved checkpoint (for example, continuing an existing branch at `implement` or `refine`), pass `--stage NAME` alongside `--flow`.

### Bundled flows

- **`audit`** (`assess` → `implement` → `refine` → `finalize`, `onComplete: "squash"`): runs the `audit` mission to write `AUDIT.md` (automatically archived as `*-initial-AUDIT.md`), implements and checks off every roadmap item in verified commits on the working branch (default up to 25 iterations), performs a weak-point refinement pass, deletes `AUDIT.md` (automatically archiving `*-final-AUDIT.md` outside Git), and atomically squashes the clean final diff onto `base` with a structured commit message.
- **`plan-and-build`** (`plan` → `build`, `onComplete: "squash"`): turns `--instructions` into ordered tasks in `tasks/`, executes the queue in `tasks` mode (default up to 25 iterations), and squashes the completed changes onto `base`.

Override stage iteration budgets for any flow via `limits.maxFlowStageIterations` (`1`–`200`) in `swag.json` / `~/.config/swag/config.json` or `--count N` on `swag run --flow` (bounded `allowIncomplete` stages remain capped at their configured `maxIterations`).

### Custom flows

Place JSON/JSONC flow files in `flows/*.json` (workspace) or `$XDG_CONFIG_HOME/swag/flows/*.json` (user), or point `--flow` directly at any flow file (`swag run --flow path/to/my-flow.json`). Discovery follows `workspace > user > bundled` precedence. See [example flows](Examples/flows.md) (or export one with `swag flow NAME > flows/my-flow.json`) and the [flow JSON Schema](Schemas/flow.schema.json). Each stage supports `name`, `mission` or inline `prompt`, `instructions`, `completion`, `mode`, `maxIterations` (1–200), per-stage `harness` (string or array) and `reviewer` overrides, `skipChecks`, and `allowIncomplete`. Unknown keys and duplicate stage names are rejected. Top-level `onComplete` accepts `"none"`, `"squash"`, `"push"`, or `"pr"` (and may be overridden on the CLI via `swag run --flow ... --action commit|squash|push|pr`).
