# Embedded Markdown templates

SwiftAgent authors substantial Markdown documents under
`Sources/SwiftAgentKit/Templates/`. `TemplatePlugin` compiles them into
SwiftAgentKit using `TemplateGenerator`. Installed executables need neither a
resource bundle nor the original files.

| Directory | IDs | Purpose |
| --- | --- | --- |
| Missions | `missions.NAME` | Bundled named missions |
| Planner | `planner.execution`, `planner.standard`, `planner.io`, `planner.tasks`, `planner.completion`, `planner.response`, `planner.prompt` | Executor contracts and prompt composition |
| Reviewer | `reviewer.prompt` | Independent evaluation |
| Tasks | `tasks.assignment`, `tasks.report`, `tasks.summary` | Active assignment, per-task report, queue summary |
| Projects | `projects.mission`, `projects.readme` | Generated project Markdown |

File paths map to lowercase dotted IDs: `Missions/documentation.md` becomes
`missions.documentation`. `catalog.json` declares the available IDs, placeholder
names, and structured mission summaries and completion criteria. The build checks
that the bundled source files and schema agree. Errors, progress messages, command
help, and generated Swift code stay in Swift.

## Product overrides

The shared `Planner/response.md` defaults to an imperative subject of at most
50 characters before the agent prefix, followed by optional `- ` detail bullets.
Git delivery preserves the subject and bullets, excluding other prose and the
completion marker, and defensively strips control characters, markdown formatting,
and duplicate prefixes from the subject. Length and wording are prompt guidance,
not hard truncation.
Products can override `planner.response` (via `Templates/Planner/response.md` or
`TemplateCatalog`) without replacing the execution contract.

A product using `AgentProductPlugin` can place replacement Markdown under its
target's `Templates/` directory:

```text
Sources/my-agent/
  agent.json
  main.swift
  prompt.md
  Templates/
    Missions/documentation.md
    Tasks/report.md
```

Add `Templates` to that target's `exclude` list; do not declare it as a resource.
The plugin emits `EmbeddedTemplates.overrides: [String: String]`, including an
empty dictionary when no override directory exists. Generated declarations have
no SwiftAgentKit dependency, so metadata-only plugin consumers still work.

Pass the resulting catalog to the agent:

```swift
let templates = try TemplateCatalog(overrides: EmbeddedTemplates.overrides)
let agent = AgentDefinition(
    name: product.name,
    executableName: product.executableName,
    mission: EmbeddedMission.prompt,
    templates: templates)
```

Replacements apply to whole documents, without inheritance or string patching.
Unknown IDs, empty/non-UTF-8 documents, duplicate normalized IDs, symlinks, and
unknown placeholders are rejected during the build. The public catalog initializer
also validates programmatically supplied overrides.

Named mission precedence is **workspace → user → product → library**. Product
mission replacements retain structured summary and completion metadata from the
catalog; runtime `mission.completionCriteria` can override completion criteria. Mission
provenance reports product replacements as `product`. A queue-local
`task-report-template.md` takes precedence over the product's `tasks.report`.
Other templates have no implicit workspace or user filesystem discovery.

The separate product `prompt.md` remains the default embedded mission. A catalog
replacement such as `Missions/documentation.md` changes that named mission, not
the product's default mission.

## Placeholders

Use `{{name}}` placeholders declared for that ID in `catalog.json`. For example,
a task report can use `{{task_id}}`, `{{outcome}}`, `{{summary}}`, or
`{{verification}}`; `planner.tasks` exposes `{{tasks_path}}`.

The renderer performs one substitution pass. Inserted mission text, reports,
paths, or other values remain literal, even when they contain placeholder syntax.
Missing values produce an error naming the template and missing fields. A
replacement may omit placeholders it does not need; it cannot add new context
variables. Engine callers supply the full context declared for their template.

```swift
let text = try templates.render(
    "planner.tasks",
    values: ["tasks_path": "assignments"])
```

Templates control prose. Git ownership, verification, acceptance, input protection,
queue transitions, and publication remain implemented and enforced by the engine.

## Maintaining bundled templates

Edit the Markdown for content changes. When introducing a template or changing its
context, update `catalog.json`, the engine's render call, and behavioral coverage
together. The generator embeds UTF-8 bytes exactly and avoids rewriting unchanged
output.

```sh
swift run TemplateGenerator Sources/SwiftAgentKit/Templates Sources/SwiftAgentKit/Templates /tmp/EmbeddedTemplateSources.swift library
swift run TemplateGenerator --mission mission.md /tmp/EmbeddedMission.swift
```

The second form is the product-default mission embedding operation used by
`AgentProductPlugin`. Both forms use the same generator and byte encoding.
