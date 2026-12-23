# SwiftAgent API and specialized agents

```text
your-agent / swag ─── SwiftAgentKit ─── ProcessSupport (C)
```

`SwiftAgentKit` provides the engine and CLI APIs through one library product and
one `import SwiftAgentKit`. The module contains the execution engine, product tooling and reusable CLI.

The engine handles the workspace lifecycle, harnesses, native Ollama, OpenAI, Anthropic, and Gemini tool loops,
processes, checks, commits, limits, history, recovery, and schedules. The CLI
handles parsing, terminal output, signal installation and return codes. Executables own process exit. `AgentProductPlugin` provides embedded
missions and typed product metadata. The library depends only on Foundation,
platform facilities, and internal C process support.
There is no dependency on a specialized application. A DocC documentation catalog is included under `Sources/SwiftAgentKit/SwiftAgentKit.docc/`.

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
`Runner.run` executes one iteration; `execute` executes a bounded sequence; `executeFlow` runs a multi-stage `Flow`.
`Runner.prompt`, `status`, `history`, `record` / `recordAsync`, `log` / `logAsync`, `pruneHistory`, `clean` / `cleanAsync`, `squash`, and `stop` provide repository operations.
`Workspace.open(at:)` and `Scheduler` (`statusAsync`, `installAsync`, `uninstallAsync`, `removeAsync`) provide non-blocking async alternatives for Swift Concurrency callers.
`Record` and `Check` report results, including session identity, harness, delivery,
outcome, phase timings, destination checkout, and pull-request URL.
`Record.succeeded` recognizes local changes, commits, pushes, PRs, and no-op results.

Implement `HarnessAdapter` for a custom harness, or use `Harnesses` for built-in
CLI integrations and native providers (`Ollama`, `OpenAI`, `Anthropic`, `Gemini`). `CommandRunner` and `CommandResult` provide bounded
subprocess execution. Errors use `AgentError`.

`Runner` is `Sendable` and its execution methods (`run`, `execute`, `executeFlow`) are `async throws`. Call `start(_:)` for a `Sendable` `RunSession` handle—or `startFlow(_:)` for a `Sendable` `FlowSession` handle—that can be shared for observation and cooperative cancellation (preserving custom `pullRequestProvider` injections).
Each `start` creates a session with its own engine callbacks and cancellation state.
Execution runs natively with Swift Concurrency (`async/await`, `URLSession.bytes`, and event-driven subprocess monitoring). The single-reader
event stream buffers events until consumed and finishes on success or error.
Setup errors propagate through the result and can occur before the first lifecycle event.
The result distinguishes an empty task queue, deadline, cancellation, iteration, token-budget (`tokenBudget`), and
consecutive-stop limits, mission completion, timeout and terminal failure.
Call `session.cancel()` to request cancellation, then await the result for cleanup.
A custom harness can observe `Task.isCancelled` or poll `ExecutionContext.isCancellationRequested`.
Dropping the handle or ending event consumption leaves execution running.
Repository locks serialize access by rejecting conflicting sessions.
Call `try await Runner.execute(_:harnesses:reviewer:onEvent:onHarnessesSelected:onProgress:onOutput:onIteration:)`
directly with the same request, optional custom adapters, and live output callback.
PR delivery can also be customized via the `PullRequestProvider` protocol.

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
`update(executable:onProgress:)` and `updateAsync(executable:onProgress:)` for programmatic use without either plugin or an
embedded mission. Product/executable identity comes from `AgentDefinition`.
See [source updater lifecycle and trust boundary](SourceUpdates.md).

`AgentCLI.run` accepts an optional `scaffoldingVersion` capability. Only the generic executable supplies its embedded product version; downstream entry points omit it. Programmatic clients can generate packages with `AgentProject.generate(identifier:name:at:dependencyVersion:repository:)`. The existing no-argument `init` configuration command remains available to downstream products.

## Workspace APIs

`Workspace(at:)` accepts ordinary directories and Git checkouts; `isGit` reports
capabilities. Load configuration with `Configuration.load(workspace:)` (pass `includeWorkspaceConfig: false`
to ignore repository-local `swag.json`, or `requireTrustedWorkspaceConfig: true` to fail closed on sensitive
workspace overrides), inspect sensitive repository-local settings with `Configuration.workspaceConfigRisks(workspace:agent:)` (`[WorkspaceConfigRisk]`), and resolve
mission text, completion criteria, and provenance together with
`configuration.resolvedMission(workspace:agent:)`. The text-only `mission` method
uses this same resolver.

Set `configuration.workspace.delivery = .local` or `.git`, `configuration.git.action = .commit`,
and `configuration.workspace.mode = .standard` or `.io` independently of `configuration.tasks.enabled`. IO path overrides
are `configuration.io.inputDir` and `configuration.io.outputDir`, and task queue settings live under `configuration.tasks` (`enabled`, `dir`, `generateReports`). `AgentDefinition` accepts `gitAction`, `mode`, and `tasks`.
Use `Runner.diagnose(at:)` to resolve a mission and probe its configured adapters.
Use `Configuration.writeNew(at:agent:)` to create a configuration file.
Records include the selected mode and delivery, plus the Git action when applicable.
Ordinary standard execution has no rollback.

Specialized Git agents can declare `"delivery": "git", "gitAction": "commit"` and a
`gitBranch` in `agent.json`. Map generated `gitAction` and `mode` into the
definition defaults when adopting those product fields.

Mission library and finite sessions use the shared Runner. `Missions.all` and
`Missions.named(_:)` expose compiled Markdown and optional completion criteria.
Set `configuration.mission.name`, `configuration.mission.completion`, or `configuration.executor` as needed.
`Runner.execute(_:)` selects configured adapters;
supply `harnesses:` for an explicit, ordered collection of adapters.
`Record.outcome` is a typed `Record.Outcome` enum; `Record.succeeded`
includes `.completed`, and `Record.usage` reports `TokenUsage` (`inputTokens`, `outputTokens`, `turns`, and optional `cachedInputTokens`) for native providers (`Ollama`, `OpenAI`, `Anthropic`, `Gemini`) and CLI harnesses that emit token usage.
Completion does not set `terminal`, which continues to indicate an operational stop. `Runner.record(id:at:dataDirectory:)` / `recordAsync` and `Runner.log(for:at:dataDirectory:)` / `logAsync` inspect saved iteration records and transcripts (`swag logs`), `Runner.clean(at:dataDirectory:dryRun:)` / `cleanAsync` returns a `CleanupReport` (`swag clean`), and `Scheduler.status(id:)` returns typed `ScheduleStatus` snapshots while `Scheduler.logs(id:tail:)` reads bounded schedule logs.

## Product CLI help

Pass `help: CLIHelp(...)` to `AgentCLI.run` to give a product its own summary,
example command lines, optional custom overview, and documentation link. Top-level
`--help` stays brief (single-screen), while `<command> --help` / `help <command>`
prints focused per-command options and product defaults. Existing callers retain
the generic help.

```swift
exit(
    await AgentCLI.run(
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
from `configuration.reviewer` (built-in, provider, or `configuration.tools` entry).
Callbacks execute synchronously. Existing `onProgress` and trailing `onIteration`
callbacks remain supported. `run` uses the same session machinery for one attempt.

```swift
var configuration = Configuration()
configuration.tasks.enabled = true
configuration.limits.maxIterations = 10
configuration.reviewer = "claude"
let result = try await Runner().execute(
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

Products can enable queued task execution through `AgentDefinition.tasks` or generated
`agent.json` `tasks` metadata (`"tasks": true`), independently of `ExecutionMode`
(`.standard` or `.io`). Queue path (`tasks.dir`) and reviewer are runtime settings, as
with executor harness selection. Consumers interpreting outcomes should handle review
and task-transition failures.

Products can opt into concise top-level help by passing `overview:` to `CLIHelp`.
The overview uses the product summary, examples, and documentation URL; `run --help`
continues to display the full shared reference. Without an overview, top-level help
continues to display that full reference. The update command is shown only when
source updates are configured.


## Flows and atomic squash

`Flows.bundled`, `Flows.load(at:origin:)`, `Flows.discover(workspace:agent:userDirectory:)`, and `Flows.named(_:workspace:agent:userDirectory:)` resolve `Flow` pipelines (composed of `FlowStage` entries and a `FlowFinalAction`: `.none`, `.squash`, `.push`, or `.pr`) using `workspace > user > bundled` precedence.
Run a flow programmatically with `Runner.executeFlow(_:harnesses:reviewer:onEvent:onStageStart:onProgress:onOutput:onIteration:)`, or launch an observable, cooperatively cancellable `FlowSession` with `Runner.startFlow(_:harnesses:reviewer:onStageStart:onOutput:)`, passing a `FlowRunRequest` (with optional `resume: true` to continue from a saved checkpoint) and receiving a `FlowRunResult` containing per-stage `FlowStageResult` values, optional `SquashResult`, optional PR URL, archived `AUDIT.md` paths, and the persisted `FlowCheckpoint`.
`Runner.executeFlow` and `Runner.startFlow` hold a single continuous repository lock across all stages and final delivery (`squash`/`push`/`pr`), preserve custom `pullRequestProvider` injections, and `Runner.flowStatus(at:dataDirectory:)` / `flowStatusAsync` inspect the saved `FlowCheckpoint` (including per-stage `FlowStageCheckpoint` progress).

```swift
let workspace = try await Workspace.open(at: directory)
let flow = try Flows.named("audit", workspace: workspace)
let flowSession = Runner().startFlow(FlowRunRequest(directory: directory, flow: flow))
for await event in flowSession.events { print(event.type) }
let flowResult = try await flowSession.result.value
print(flowResult.succeeded, flowResult.squashResult?.commit ?? "none")
```

To squash a topic branch onto a base branch directly (matching `swag squash` and `GitAction.squash`), call `Runner.squash(at:branch:into:message:configuration:harness:useHarness:deleteBranch:dataDirectory:onProgress:)`, which returns a `SquashResult` with the resulting commit SHA, message, and branch status.

## Product template catalogs

`AgentDefinition.templates` supplies the product's embedded Markdown catalog.
Construct it with `try TemplateCatalog(overrides: EmbeddedTemplates.overrides)`
when using `AgentProductPlugin`, or pass an explicit dictionary of replacements.
Omitting it uses `TemplateCatalog.bundled`. The catalog exposes throwing
`template(_:)` and `render(_:values:)` methods; `TemplateCatalog.identifiers`
lists known IDs. See [Templates](Templates.md) for schemas and precedence.

`AgentProject.generate` also accepts a `templates` catalog for its generated
mission and README. Execution and review use the catalog carried by their agent.
