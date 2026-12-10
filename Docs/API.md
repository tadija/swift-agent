# SwiftAgent API and specialized agents

```text
your-agent / swag ─── SwiftAgentKit ─── ProcessSupport (C)
```

`SwiftAgentKit` provides the engine and CLI APIs through one library product and
one `import SwiftAgentKit`. The module contains the execution engine, product tooling and reusable CLI.

The engine handles the workspace lifecycle, harnesses, native Ollama tool loop,
processes, checks, commits, limits, history, recovery, and schedules. The CLI
handles parsing, terminal output, signal installation and return codes. Executables own process exit. `AgentProductPlugin` provides embedded
missions and typed product metadata. The library depends only on Foundation,
platform facilities, and internal C process support.
There is no dependency on a specialized application.

## Create a specialized executable

Use the [complete declarative product guide](BuildTooling.md) for a three-file
agent, plugin manifests, schema, and generated APIs. Public package products
are `SwiftAgentKit`, `swag`, and `AgentProductPlugin`.

The plugin is optional. A programmatic executable may construct
`AgentDefinition(name:executableName:mission:)` and pass it to `AgentCLI.run`.
`AgentCLI.run` accepts optional `arguments`, `version`, and
`sourceUpdate: SourceUpdateConfiguration?`. It returns `Int32` without exiting
the process.

## Programmatic execution

```swift
import Foundation
import SwiftAgentKit

let directory = URL(fileURLWithPath: "/path/to/repository")
let agent = AgentDefinition(
    name: "Documentation Agent", executableName: "doc-agent", mission: "Improve one missing or incorrect usage example.")
var configuration = try Configuration.load(workspace: Workspace(at: directory), agent: agent)
configuration.limits.maxIterations = 3
let session = Runner(agent: agent).start(RunRequest(directory: directory, configuration: configuration))
for await event in session.events { print(event.type) }
let result = try await session.result.value
print(result.stopReason, result.records.count)
```

Use `Configuration(agent: agent)` for defaults without loading files. Create or
load configuration with the same agent to apply its identity and stop defaults.
`Runner.run` executes one iteration; `execute` executes a bounded sequence.
`Runner.prompt`, `status`, `history`, and `stop` provide repository operations.
`Record` and `Check` report results, including session identity, harness, delivery,
outcome, phase timings, destination checkout, and pull-request URL.
`Record.succeeded` recognizes local changes, commits, pushes, PRs, and no-op results.

Implement `HarnessAdapter` for a custom harness, or use `Harnesses` for built-in
CLI integrations and Ollama. `CommandRunner` and `CommandResult` provide bounded
subprocess execution. Errors use `AgentError`.

`Runner` is a synchronous, non-Sendable object. Keep it on its owning actor or thread.
The Sendable session handle can be shared for observation and cancellation.
Each `start` creates a session with its own engine callbacks and cancellation state.
Blocking process and harness work runs on a background queue. The single-reader
event stream buffers events until consumed and finishes on success or error.
Setup errors propagate through the result and can occur before the first lifecycle event.
The result distinguishes an empty task queue, deadline, cancellation, iteration and
consecutive-stop limits, mission completion, timeout and terminal failure.
Call `session.cancel()` to request cancellation, then await the result for cleanup.
A custom harness can poll `ExecutionContext.isCancellationRequested` during synchronous work.
Dropping the handle or ending event consumption leaves execution running.
Repository locks serialize access by rejecting conflicting sessions.
Synchronous clients can call `Runner.execute(_:harnesses:reviewer:onEvent:onHarnessesSelected:onProgress:onIteration:)`
with the same request and optional custom adapters.

An explicit `dataDirectory` replaces the resolved state root. Supply distinct
roots for distinct agents when overriding it.

Build-time `agent.json` may declare an optional `gitIdentity` product default.
Pass generated `EmbeddedProduct.metadata.gitIdentity` to `AgentDefinition`;
omission/null preserves the derived identity. Runtime configuration and `--identity`
retain their precedence. See [build tooling](BuildTooling.md) for validation.

Applications can set `AgentDefinition(delivery: .git, gitBranch: "doc-agent", gitAction: .commit)`
to override the engine's local-on-current-branch defaults. CLI options, repository
config, and user config take precedence. Build metadata may declare `delivery` and
`gitBranch`; pass their generated values to those initializer arguments. See
[delivery options](Configuration.md#delivery-and-branches).

Definitions contain a display name, executable name, optional Markdown mission,
and optional commit identity, branch/state namespaces, and consecutive
no-candidate limit. Executable and namespace components must be nonempty ASCII
letters, digits, hyphens, or underscores. Defaults derive from the executable
name; custom namespaces should be unique per agent. Explicit blank missions fail
unless a prompt file replaces them. A generic run requires an explicit mission.

## Distribution

The generic executable uses `AgentProductPlugin` and its target-local
`agent.json`. Specialized executables use the same plugin, with an optional
`prompt.md` mission.
Generated source contains the declared name/version and product identity.
The plugin uses an explicit `build` value when provided, otherwise the consuming
package's short Git hash or a UTC timestamp (`yyyyMMddHHmmss`) without Git metadata.
`product.build` holds that identifier; `product.displayVersion` formats
`name version (build)` for `--version`. No source paths are embedded.
Libraries do not generate mission or executable metadata. Installed binaries
require no source checkout or Markdown resource; explicit runtime mission files
remain caller-owned inputs. External harnesses and project toolchains remain
runtime requirements. Default Linux builds dynamically link Swift and Foundation
runtime libraries: recipients need compatible libraries, such as those supplied by
the Swift toolchain. A standalone product embeds its inputs; it is not a promise
of a statically linked binary. Supply the version display string through `AgentCLI.run`.

`SourceUpdateConfiguration(repository:reference:)` is a throwing initializer;
`reference` defaults to `main`. `SourceUpdater(configuration:agent:)` exposes
`update(executable:onProgress:)` for programmatic use without either plugin or an
embedded mission. Product/executable identity comes from `AgentDefinition`.
See [source updater lifecycle and trust boundary](SourceUpdates.md).

`AgentCLI.run` accepts an optional `scaffoldingVersion` capability. Only the generic executable supplies its embedded product version; downstream entry points omit it. Programmatic clients can generate packages with `AgentProject.generate(identifier:name:at:dependencyVersion:repository:)`. The existing no-argument `init` configuration command remains available to downstream products.

## Workspace APIs

`Workspace(at:)` accepts ordinary directories and Git checkouts; `isGit` reports
capabilities. Load configuration with `Configuration.load(workspace:)` and resolve
mission text, completion criteria, and provenance together with
`configuration.resolvedMission(workspace:agent:)`. The text-only `mission` method
uses this same resolver.

Set `configuration.delivery = .local` or `.git`, `configuration.git.action = .commit`,
and `configuration.mode = .standard`, `.io`, or `.tasks` independently. IO path overrides
are `configuration.io.inputPath` and `configuration.io.outputPath`. `AgentDefinition` accepts `gitAction` and
`mode`.
Use `Runner.diagnose(at:)` to resolve a mission and probe its configured adapters.
Use `Configuration.writeNew(at:agent:)` to create a configuration file.
Records include the selected mode and delivery, plus the Git action when applicable.
Ordinary standard execution has no rollback.

Specialized Git agents can declare `"delivery": "git", "gitAction": "commit"` and a
`gitBranch` in `agent.json`. Map generated `gitAction` and `mode` into the
definition defaults when adopting those product fields.

Mission library and finite sessions use the shared Runner. `Missions.all` and
`Missions.named(_:)` expose compiled Markdown and optional completion criteria.
Set `configuration.mission.name`, `configuration.mission.completionCriteria`, or `configuration.harness.rotation` as needed.
`Runner.execute(_:)` selects configured adapters;
supply `harnesses:` for an explicit, ordered collection of adapters.
`Record.succeeded`
includes `completed`; consumers switching on outcome strings should handle it.
Completion does not set `terminal`, which continues to indicate an operational stop.

## Product CLI help

Pass `help: CLIHelp(...)` to `AgentCLI.run` to give a product its own summary,
example command lines, and documentation link. Commands, options, and defaults
continue to come from the shared CLI. Existing callers retain the generic help.

```swift
exit(
    AgentCLI.run(
        agent: agent, version: product.displayVersion,
        help: CLIHelp(
            summary: "small, verified codebase improvements.", examples: ["my-agent run", "my-agent run --count 5"],
            documentationURL: "https://github.com/your-organization/my-agent#usage")))
```

Examples are complete command lines, printed verbatim. Omit `examples` to use the
generic mission examples. Help customization belongs in the executable entry
point; it does not change parsing, mission selection, or runtime configuration.


## Review, tasks, and execution events

Execution methods accept an optional `reviewer: any HarnessAdapter` and
`onEvent: (ExecutionEvent) -> Void` callback. Omitted reviewer adapters are selected
from `configuration.reviewer.harness`; custom review uses `configuration.reviewer.command`.
Callbacks execute synchronously. Existing `onProgress` and trailing `onIteration`
callbacks remain supported. `run` uses the same session machinery for one attempt.

```swift
var configuration = Configuration()
configuration.mode = .tasks
configuration.limits.maxIterations = 10
configuration.reviewer.harness = "claude"
let result = try Runner().execute(
    RunRequest(directory: directory, configuration: configuration), onEvent: { event in print(event.type, event.sessionID) })
```

`Missions.discover(workspace:agent:)` and the workspace-aware `Missions.named`
resolve the effective personal library; `Missions.all` and `Missions.named(_:)`
retain the bundled-only API. Mission values expose immutable `origin` and optional `sourcePath`.
`Configuration.resolvedMission` returns the effective criteria after applying
runtime overrides; there is no separate bundled-only criteria property.
History uses the current record schema, including required mode, delivery and session identity.
`ExecutionEvent` is Codable; CLI encoding uses ISO-8601 dates. See
[workflows](Workflows.md) for the event schema and lifecycle guarantees.

Products can select `.tasks` through `AgentDefinition.mode` or generated
`agent.json` mode metadata. Queue path and reviewer are runtime settings, as
with executor harness selection. Exhaustive mode switches must add `.tasks`; consumers
interpreting outcomes should handle review and task-transition failures.

Products can opt into concise top-level help by passing `overview:` to `CLIHelp`.
The overview uses the product summary, examples, and documentation URL; `run --help`
continues to display the full shared reference. Without an overview, top-level help
continues to display that full reference. The update command is shown only when
source updates are configured.


## Product template catalogs

`AgentDefinition.templates` supplies the product's embedded Markdown catalog.
Construct it with `try TemplateCatalog(overrides: EmbeddedTemplates.overrides)`
when using `AgentProductPlugin`, or pass an explicit dictionary of replacements.
Omitting it uses `TemplateCatalog.bundled`. The catalog exposes throwing
`template(_:)` and `render(_:values:)` methods; `TemplateCatalog.identifiers`
lists known IDs. See [Templates](Templates.md) for schemas and precedence.

`AgentProject.generate` also accepts a `templates` catalog for its generated
mission and README. Execution and review use the catalog carried by their agent.
