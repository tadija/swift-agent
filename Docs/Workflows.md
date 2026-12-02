# Review, events, and tasks

These capabilities use the existing Runner, verification, history, and delivery
mechanisms. They are optional; standard and IO runs retain their defaults.

## Independent review

```sh
swift-agent run --mission documentation --harness codex --reviewer claude --count 3
```

`reviewerHarness` selects one reviewer independently of `harness` or `harnesses`.
The reviewer is detected before execution and does not consume rotation slots.
It runs after all configured final verification commands pass, before delivery.
No-candidate attempts are not reviewed unless they claim finite completion.
`--skip-checks` still explicitly skips project commands; review never substitutes
for configured deterministic verification.

Choose a reviewer that supports running in an ordinary directory; use a custom
reviewer command when its CLI requires additional flags. The engine does not
initialize Git metadata in the evaluation copy.

The reviewer receives the mission and completion criteria, executor report,
changed paths/diff (Git diff capped at 100,000 characters), verification commands
and their results (each output capped at 8,000 characters), and mode/layout/task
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

For a custom reviewer, configure its command separately from the executor:

```json
{
  "reviewerHarness": "custom",
  "reviewerCommand": ["my-reviewer", "{prompt}"]
}
```

Reviewers reuse the usual harness/Ollama settings without adapter-specific rewrites.
Reviewer selection uses
normal permission mode, independently of an executor's `--yolo` flag. Reusing a
harness name is allowed; review is a separate invocation, not a conversation.

A disposable copy prevents reviewer edits from entering accepted deliverables;
it is not an OS sandbox. Harnesses still run with the account's permissions.
Ordinary standard/tasks execution runs directly: rejection cannot roll back the
executor's edits. Git and IO proposals remain isolated until accepted delivery.
Review is a model judgment, not a correctness guarantee.

## Configure rotation and review

Review is optional and complements verification. Save shared run settings in
`swift-agent.json` (or the specialized product's configuration file):

```json
{
  "missionName": "documentation",
  "harnesses": ["codex", "claude"],
  "reviewerHarness": "claude",
  "maxIterations": 6,
  "verification": ["python3 -m unittest discover -s tests"]
}
```

Use checks appropriate to the workspace. A product with an embedded mission can
omit `missionName` to keep its default assignment. The executor rotates while the
reviewer stays fixed. CLI options override saved values; for example,
`--harness codex` replaces the configured rotation for one run. Each invocation
of an executor or reviewer starts a fresh conversation.

## JSON Lines output

```sh
swift-agent run --mission documentation --format jsonl > events.jsonl
```

Human output is the default. `--format jsonl` writes only one JSON object per line
to stdout; progress and diagnostics use stderr. Harness output, prompts, check
commands/output, configuration values, and reviewer reasoning are excluded from
events. Existing history retains diagnostics under the existing retention policy.
Workspace paths and task filenames are included, so treat the event stream as
local operational data.

Every event has `schemaVersion: 1`, `type`, ISO-8601 `timestamp`, `sessionID`, and
`workspace`. Iteration events also have `iterationID`, `branch`, `harness`, `mode`,
`layout`, `outcome`, `terminal`, `checkCount`, and `failedCheckCount`, `baselineCheckCount`, and `failedBaselineCheckCount`; `phase` and `taskPath`
appear when applicable. Optional fields are omitted rather than encoded as null.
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
| `mission_completed` | Verified finite completion, after required delivery |
| `task_claimed`, `task_resumed`, `task_completed` | Engine-owned queue transitions |
| `failure` | Failed iteration or run setup; details remain on stderr/in history |

Phases skipped for an empty check list need not emit a start event. A failure may
end a phase without a corresponding operation-finished event; use
`iteration_finished`/`run_finished` and outcome as the authoritative boundary.
Setup errors before a session starts emit a CLI `failure` with a generated session
ID. Library callbacks begin once session setup and harness detection succeed.
JSONL uses the same exit codes as human output; an empty task queue succeeds.

## Tasks layout

```text
tasks/
    001-first-task.md
    002-second-task.md
    wip/
    done/
```

```sh
swift-agent run --layout tasks --count 10
swift-agent run --layout tasks --mode git --action push --count 10
```

Each direct `.md` file is a finite assignment against the workspace. Files are
claimed in case-sensitive filename order. The engine moves one file to `wip/`
before invoking a harness; an existing active task is resumed first. Multiple
active Markdown files are an error. Other files and subdirectories are ignored.
Blank/invalid UTF-8 files and nonregular Markdown entries fail rather than execute.

The selected/embedded mission provides reusable guidance; the task supplies the
concrete assignment. No separate mission is required for generic task runs. Task
completion uses the existing exact completion marker, final verification, review
when configured, and acceptance gates. Tasks inherit standard workspace change
protections and automatic Swift checks. Other Git workspaces need configured
verification or explicit `[]`, as with standard layout.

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

Task lifecycle files stay in the **invocation workspace** in every delivery mode.
Their moves are filesystem control state, left unstaged for the user to track;
they are not automatically committed or pushed with candidate changes. This keeps
queue transitions separate from branch/worktree publication and avoids marking a
task done before remote delivery succeeds. Do not move the same queue between
linked worktrees during a run. Candidate changes to the queue are protected.

`tasksPath` overrides the relative queue root (default `tasks`). The engine rejects
traversal, symlink paths, multiple active files, and destination overwrites. An
exclusive queue lock serializes cooperating products/data roots sharing that
physical queue. The hidden `.swift-agent-tasks.lock` file is persistent and can be
ignored by Git. Locks are released by the OS after interruption. Task lifecycle
operations do not replace OS isolation or protect against arbitrary shell commands
and concurrent manual edits; avoid editing an active queue. Ordinary direct runs
can leave rejected executor edits behind.
