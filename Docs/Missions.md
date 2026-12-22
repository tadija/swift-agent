# Missions

A mission describes the objective, constraints, and expected result in UTF-8
Markdown. SwiftAgent adds its execution contract, project instructions, and recent
history. Missions do not need to repeat the engine's verification or delivery rules.

## Built-in examples

`swag mission list` lists the effective workspace, user, and bundled library.
`swag mission NAME` prints a mission's Markdown. Bundled examples are compiled into the executable and
need no checkout or download.

| Mission | Mode | Task |
| --- | --- | --- |
| `audit` | `standard` | Audit the codebase and write a prioritized roadmap in `AUDIT.md` |
| `boy-scout` | `standard` | Leave the codebase a little better than you found it |
| `documentation` | `standard` | Improve one useful piece of project documentation per iteration |
| `code-review` | `standard` | Find, fix, and verify one concrete defect per iteration |
| `release-notes` | `io` | Produce `output/release-notes.md` from supplied source material |
| `translation` | `io` | Translate supplied documents into `output/`; specify the target language in input instructions |
| `tasks` | `tasks` | Fulfill queued assignments with built-in task and directory reports |
| `planning` | `standard` | Turn an idea from `--instructions` into ordered assignments in `tasks/` |
| `data-extraction` | `io` | Produce `output/records.json` and `output/report.md`; supply a schema if needed |

Select the mode explicitly; choosing a mission does not change mode, delivery,
or iteration limits. `boy-scout`, `documentation`, and `code-review` are continuous. The IO examples include
completion criteria and stop after a completion claim passes verification and
acceptance, including when existing output already fulfills the objective.

```sh
swag run --mission documentation --count 3
swag run --mission data-extraction --mode io --count 10
```

An IO workspace conventionally contains `input/` for source material and `output/`
for deliverables. Input is optional and preserved; existing output is refined
across iterations and runs. Binary files and nested directories are supported.
Only output artifacts are delivered; intermediate files are discarded.
See [IO mode](Configuration.md#io-mode-and-ordinary-directories) for checks,
path configuration, and isolation details.

## Customize a mission

Export an example, edit it, and select the file:

```sh
swag mission documentation > mission.md
# Edit mission.md to describe your objective and constraints.
swag run --mission mission.md --count 3
```

Or write your own Markdown. For example, save this as `mission.md`:

```markdown
# CLI examples
Improve one missing or incorrect command-line example per iteration.
Check commands against the implementation. Preserve public behavior and the
project's documentation style. Leave the workspace unchanged if no useful fix exists.
```

To reuse it, set `"mission": { "prompt": "mission.md" }` in `swag.json`. See the
[example missions](Examples/missions.md) and [complete configuration example](Examples/swag-complete.json).
To distribute it as a standalone executable, use
`swag init my-agent` and edit `Sources/my-agent/prompt.md`; see
[agent scaffolding](BuildTooling.md#agent-project-scaffolding).

## Finite assignments and verification

For a custom finite task, describe the deliverables in the mission and provide
explicit completion criteria:

```sh
swag run --mission mission.md --mode io --count 10 \
  --completion "Every input document has a reviewed summary in output/."
```

Configure artifact checks (such as `test -s output/records.json`) for stronger completion assurance;
add content or schema validation appropriate to your assignment.
Continuous missions instead stop at execution limits or repeated empty attempts
or failures. See [operations](Operations.md) for stopping and recovery.

A custom prompt replaces a named mission, including its built-in completion
criteria. Explicit runtime criteria can accompany any mission source. See
[configuration](Configuration.md#reusable-missions-rotation-and-completion) for
precedence and sequential harness rotation.

## Personal mission discovery

Save a UTF-8 Markdown file as `missions/NAME.md` in the workspace, or in
`$XDG_CONFIG_HOME/<namespace>/missions/` (normally `~/.config/swag/missions/`).
Only direct regular `.md` files are discovered; symlink files are ignored.

`swag mission list` lists effective missions with origins. Inspection prints
Markdown to stdout and origin/path information to stderr, so exporting a mission
still produces a usable prompt file. A workspace name shadows the same user name;
a user name shadows a bundled name. Custom missions do not inherit a shadowed
bundled mission's completion criteria. Supply YAML frontmatter or runtime criteria for finite work.

### Mission frontmatter metadata

Workspace/user missions (`missions/NAME.md`) and explicit mission Markdown files (`--mission PATH`) may start with an optional YAML frontmatter block (`---` ... `---`) declaring any subset of `summary`, `completionCriteria`, and `mode` (`standard`, `io`, or `tasks`):

```markdown
---
summary: Extract structured release metadata
completionCriteria: output/records.json validates against input/schema.json
mode: io
---

Read input/ and write output/records.json.
```

Unknown frontmatter keys or empty Markdown bodies fail validation. Runtime `mission.completionCriteria` / `--completion` takes precedence over frontmatter `completionCriteria`. When `workspace.mode` is the default (`standard`), frontmatter `mode` is applied automatically during prompt preview and execution.

An explicit mission file (`--mission PATH`) or configured `mission.prompt` takes precedence over a selected name;
an embedded product mission remains the fallback. The selected text and criteria
are frozen for each session. Invalid UTF-8 or blank discovered missions fail with
an actionable path diagnostic. There is no remote lookup or installation step.

Workspace directory names are case-insensitive and may start with one dot:
`missions/`, `Missions/`, `.missions/`, and `.MISSIONS/` are all recognized.
Use one variant per workspace; multiple matches are an ambiguity error.
This applies to workspace discovery; the user-global location stays unchanged.
An explicit `--mission PATH` can select a file directly.

Workspace `missions/` is shared by products using the same workspace, just like
`tasks/`, `input/`, and `output/`. User-global missions remain in each product's
XDG configuration namespace.

## Plan and execute tasks

Turn an idea into a queue using the `planning` mission in standard mode:

```sh
swag run --mission planning --instructions "Add search to the notes app" --count 3
swag run --mission tasks --mode tasks --count 20
```

Planning reuses an existing tasks directory variant, or creates `tasks/`, with ordered Markdown assignments including context,
dependencies, acceptance criteria, and verification. It preserves existing work and
plans without implementing. Supply the idea with `--instructions`. Mission selection
does not change mode; execute the resulting queue with `--mode tasks`.
Use `modes.tasks.tasksDir` to select a different queue for execution. Each task receives a
`<task-name>-report.md`; `tasks-report.md` tracks the directory's overall progress.
See [tasks mode](Workflows.md#tasks-mode) for reporting and delivery details.

## Named mission or prompt file

`run --mission NAME|PATH` accepts either a reusable mission name or a Markdown file path.
A bare name resolves in `workspace > user > bundled` order (bundled missions may include built-in completion criteria).
A value containing `/` or ending in `.md` (or matching an existing file) reads that exact Markdown file directly, bypassing discovery and replacing any configured or embedded mission; relative CLI paths resolve from the invocation directory.
A mission file may declare optional YAML frontmatter (`summary`, `completionCriteria`, `mode`), and runtime `--completion TEXT` overrides frontmatter or bundled criteria.
Both forms use the same execution contract and neither selects delivery.
