# Missions

A mission describes the objective, constraints, and expected result in UTF-8
Markdown. SwiftAgent adds its execution contract, project instructions, and recent
history. Missions do not need to repeat the engine's verification or delivery rules.

## Built-in examples

`swift-agent mission list` lists the effective workspace, user, and bundled library.
`swift-agent mission NAME` prints a mission's Markdown. Bundled examples are compiled into the executable and
need no checkout or download.

| Mission | Layout | Task |
| --- | --- | --- |
| `documentation` | `standard` | Improve one useful piece of project documentation per iteration |
| `code-review` | `standard` | Find, fix, and verify one concrete defect per iteration |
| `release-notes` | `io` | Produce `output/release-notes.md` from supplied source material |
| `translation` | `io` | Translate supplied documents into `output/`; specify the target language in input instructions |
| `tasks` | `tasks` | Fulfill queued assignments with built-in task and directory reports |
| `planning` | `standard` | Turn an idea from `--instructions` into ordered assignments in `tasks/` |
| `data-extraction` | `io` | Produce `output/records.json` and `output/report.md`; supply a schema if needed |

Select the layout explicitly; choosing a mission does not change layout, delivery,
or iteration limits. `documentation` and `code-review` are continuous. The IO examples include
completion criteria and stop after a completion claim passes verification and
acceptance, including when existing output already fulfills the objective.

```sh
swift-agent run --mission documentation --count 3
swift-agent run --mission data-extraction --layout io --count 10
```

An IO workspace conventionally contains `input/` for source material and `output/`
for deliverables. Input is optional and preserved; existing output is refined
across iterations and runs. Binary files and nested directories are supported.
Only output artifacts are delivered; intermediate files are discarded.
See [IO layout](Configuration.md#io-layout-and-ordinary-directories) for checks,
path configuration, and isolation details.

## Customize a mission

Export an example, edit it, and select the file:

```sh
swift-agent mission documentation > mission.md
# Edit mission.md to describe your objective and constraints.
swift-agent run --prompt mission.md --count 3
```

Or write your own Markdown. For example, save this as `mission.md`:

```markdown
# CLI examples
Improve one missing or incorrect command-line example per iteration.
Check commands against the implementation. Preserve public behavior and the
project's documentation style. Leave the workspace unchanged if no useful fix exists.
```

To reuse it, set `"prompt": "mission.md"` in `swift-agent.json`. See the
[example prompt](Examples/PROMPT.md) and [runtime configuration](Examples/swift-agent.json).
To distribute it as a standalone executable, use
`swift-agent init my-agent` and edit `Sources/my-agent/prompt.md`; see
[agent scaffolding](BuildTooling.md#agent-project-scaffolding).

## Finite assignments and verification

For a custom finite task, describe the deliverables in the mission and provide
explicit completion criteria:

```sh
swift-agent run --prompt mission.md --layout io --count 10 \
  --completion-criteria "Every input document has a reviewed summary in output/."
```

Configure artifact checks for stronger completion assurance. The
[finite IO configuration](Examples/finite-io.json) demonstrates output existence
checks; add content or schema validation appropriate to your assignment.
Continuous missions instead stop at execution limits or repeated empty attempts
or failures. See [operations](Operations.md) for stopping and recovery.

A custom prompt replaces a named mission, including its built-in completion
criteria. Explicit runtime criteria can accompany any mission source. See
[configuration](Configuration.md#reusable-missions-rotation-and-completion) for
precedence and sequential harness rotation.

## Personal mission discovery

Save a UTF-8 Markdown file as `missions/NAME.md` in the workspace, or in
`$XDG_CONFIG_HOME/<namespace>/missions/` (normally `~/.config/swift-agent/missions/`).
Only direct regular `.md` files are discovered; symlink files are ignored.

`swift-agent mission list` lists effective missions with origins. Inspection prints
Markdown to stdout and origin/path information to stderr, so exporting a mission
still produces a usable prompt file. A workspace name shadows the same user name;
a user name shadows a bundled name. Custom missions do not inherit a shadowed
bundled mission's completion criteria. Supply runtime criteria for finite work.

Explicit `--prompt` or configured `prompt` takes precedence over a selected name;
an embedded product mission remains the fallback. The selected text and criteria
are frozen for each session. Invalid UTF-8 or blank discovered missions fail with
an actionable path diagnostic. There is no remote lookup or installation step.

Workspace directory names are case-insensitive and may start with one dot:
`missions/`, `Missions/`, `.missions/`, and `.MISSIONS/` are all recognized.
Use one variant per workspace; multiple matches are an ambiguity error.
This applies to workspace discovery; the user-global location stays unchanged.
An explicit `--prompt PATH` can select a file directly.

Workspace `missions/` is shared by products using the same workspace, just like
`tasks/`, `input/`, and `output/`. User-global missions remain in each product's
XDG configuration namespace.

## Plan and execute tasks

Turn an idea into a queue using the `planning` mission in standard layout:

```sh
swift-agent run --mission planning --instructions "Add search to the notes app" --count 3
swift-agent run --mission tasks --layout tasks --count 20
```

Planning reuses an existing tasks directory variant, or creates `tasks/`, with ordered Markdown assignments including context,
dependencies, acceptance criteria, and verification. It preserves existing work and
plans without implementing. Supply the idea with `--instructions`. Mission selection
does not change layout; execute the resulting queue with `--layout tasks`.
Use `tasksPath` to select a different queue for execution. Each task receives a
`<task-name>-report.md`; `tasks-report.md` tracks the directory's overall progress.
See [tasks layout](Workflows.md#tasks-layout) for reporting and delivery details.

## Named mission or prompt file

`run --mission NAME` resolves a reusable mission by name: workspace, then user,
then bundled library. A bundled mission may include built-in completion criteria.
`run --prompt PATH` reads that exact Markdown file, bypassing discovery and replacing
the named or embedded mission. Relative CLI paths resolve from the invocation
directory. A prompt file supplies text only; use `--completion-criteria TEXT` for
finite completion. Runtime completion criteria can accompany either option.
The two options cannot be supplied together on the CLI. Both use the same execution
contract and neither selects layout or delivery mode.
