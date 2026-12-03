# SwiftAgent API and specialized agents

```text
your-agent / swift-agent ─── SwiftAgentKit ─── ProcessSupport (C)
```

`SwiftAgentKit` provides the engine and CLI APIs through one library product and
one `import SwiftAgentKit`. Its sources are organized into `Engine` and `CLI`
folders within the same module.

The engine handles the workspace lifecycle, harnesses, native Ollama tool loop,
processes, checks, commits, limits, history, recovery, and schedules. The CLI
handles parsing, terminal output, signal installation, return codes, and source
updates. Executables own process exit. `AgentProductPlugin` provides embedded
missions and typed product metadata. The library depends only on Foundation,
platform facilities, and internal C process support.
There is no dependency on a specialized application.

## Create a specialized executable

Use the [complete declarative product guide](BuildTooling.md) for a three-file
agent, plugin manifests, schema, and generated APIs. Public package products
are `SwiftAgentKit`, `swift-agent`, and `AgentProductPlugin`.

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
let agent = AgentDefinition(name: "Documentation Agent", executableName: "doc-agent",
                            mission: "Improve one missing or incorrect usage example.")
var configuration = try Configuration.load(workspace: Workspace(at: directory), agent: agent)
configuration.maxIterations = 3
let harness = try Harnesses.select(configuration: configuration, directory: directory)
let records = try Runner(agent: agent).runSession(
    at: directory, configuration: configuration, harness: harness,
    onProgress: { print($0) }, onIteration: { print($0.outcome) })
```

Use `Configuration(agent: agent)` for defaults without loading files. Create or
load configuration with the same agent to apply its identity and stop defaults.
`Runner.run` executes one iteration; `runSession` executes a bounded sequence.
`Runner.prompt`, `status`, `history`, and `stop` provide repository operations.
`Record` and `Check` report results, including session identity, harness, mode,
outcome, phase timings, destination checkout, and pull-request URL.
`Record.succeeded` recognizes local changes, commits, pushes, PRs, and no-op results.

Implement `HarnessAdapter` for a custom harness, or use `Harnesses` for built-in
CLI integrations and Ollama. `CommandRunner` and `CommandResult` provide bounded
subprocess execution. Errors use `AgentError`.

Process and harness APIs are synchronous. Cancellation is cooperative through
`Cancellation` and repository stop markers, with process-group termination and
bounded grace periods. Programmatic callers install signal handlers explicitly
with `Cancellation.install()`. Cancellation state is process-wide: run one session
at a time in an embedding process. Concurrent sessions within one process and
task-local cancellation are not supported.

An explicit `dataDirectory` replaces the resolved state root. Supply distinct
roots for distinct agents when overriding it.

Build-time `agent.json` may declare an optional `gitIdentity` product default.
Pass generated `EmbeddedProduct.metadata.gitIdentity` to `AgentDefinition`;
omission/null preserves the derived identity. Runtime configuration and `--identity`
retain their precedence. See [build tooling](BuildTooling.md) for validation.

Applications can set `AgentDefinition(defaultMode: .git, defaultBranch: "doc-agent", defaultGitAction: .commit)`
to override the engine's local-on-current-branch defaults. CLI options, repository
config, and user config take precedence. Build metadata may declare `mode` and
`gitBranch`; pass their generated values to those initializer arguments. See
[delivery modes](Configuration.md#delivery-modes-and-branches).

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

`AgentCLI.run` accepts an optional `scaffoldingVersion` capability. Only the generic executable supplies its embedded product version; downstream entry points omit it. Project generation remains internal to the CLI implementation, separate from the runtime engine. The existing no-argument `init` configuration command remains available to downstream products.

## Workspace APIs

`Workspace(at:)` accepts ordinary directories and Git checkouts; `isGit` reports
capabilities. Load configuration with `Configuration.load(workspace:)` and resolve
mission text, completion criteria, and provenance together with
`configuration.resolvedMission(workspace:agent:)`. The text-only `mission` method
uses this same resolver.

Set `configuration.mode = .local` or `.git`, `configuration.gitAction = .commit`,
and `configuration.layout = .standard` or `.io` independently. IO path overrides
are `inputPath` and `outputPath`. `AgentDefinition` accepts `defaultGitAction` and
`defaultLayout`.
Records include the selected mode and optional `gitAction`/`layout` metadata.
Ordinary standard execution has no rollback.

Specialized Git agents can declare `"mode": "git", "gitAction": "commit"` and a
`gitBranch` in `agent.json`. Map generated `gitAction` and `layout` into the
definition defaults when adopting those product fields.

Mission library and finite sessions use the shared Runner. `Missions.all` and
`Missions.named(_:)` expose compiled Markdown and optional completion criteria.
Set `Configuration.missionName`, `completionCriteria`, or `harnesses` as needed.
`Runner.runSession(at:configuration:...)` selects configured adapters;
`runSession(at:configuration:harnesses:...)` accepts an ordered nonempty collection
of adapters for embedding and deterministic tests. The existing single-adapter APIs
remain compatible and explicitly use their supplied adapter. `Record.succeeded`
includes `completed`; consumers switching on outcome strings should handle it.
Completion does not set `terminal`, which continues to indicate an operational stop.

## Product CLI help

Pass `help: CLIHelp(...)` to `AgentCLI.run` to give a product its own summary,
example command lines, and documentation link. Commands, options, and defaults
continue to come from the shared CLI. Existing callers retain the generic help.

```swift
exit(AgentCLI.run(agent: agent, version: product.displayVersion,
    help: CLIHelp(
        summary: "small, verified codebase improvements.",
        examples: ["my-agent run", "my-agent run --count 5"],
        documentationURL: "https://github.com/your-organization/my-agent#usage")))
```

Examples are complete command lines, printed verbatim. Omit `examples` to use the
generic mission examples. Help customization belongs in the executable entry
point; it does not change parsing, mission selection, or runtime configuration.


## Review, tasks, and execution events

Runner session overloads accept an optional `reviewer: any HarnessAdapter` and
`onEvent: (ExecutionEvent) -> Void` callback. Omitted reviewer adapters are selected
from `Configuration.reviewerHarness`; custom review uses `reviewerCommand`.
Callbacks execute synchronously. Existing `onProgress` and trailing `onIteration`
callbacks remain supported. `run` uses the same session machinery for one attempt.

```swift
var configuration = Configuration()
configuration.layout = .tasks
configuration.maxIterations = 10
configuration.reviewerHarness = "claude"
let records = try Runner().runSession(
    at: directory, configuration: configuration,
    onEvent: { event in print(event.type, event.sessionID) })
```

`Missions.discover(workspace:agent:)` and the workspace-aware `Missions.named`
resolve the effective personal library; `Missions.all` and `Missions.named(_:)`
retain the bundled-only API. Mission values expose immutable `origin` and optional `sourcePath`.
`Configuration.resolvedMission` returns the effective criteria after applying
runtime overrides; there is no separate bundled-only criteria property.
`Record.review` and `Record.taskPath` decode as nil for existing history.
`ExecutionEvent` is Codable; CLI encoding uses ISO-8601 dates. See
[workflows](Workflows.md) for the event schema and lifecycle guarantees.

Products can select `.tasks` through `AgentDefinition.defaultLayout` or generated
`agent.json` layout metadata. Queue path and reviewer are runtime settings, as
with executor harness selection. Downstream callers need no source changes to
keep existing behavior. Exhaustive layout switches must add `.tasks`; consumers
interpreting outcomes should handle review and task-transition failures.

Products can opt into concise top-level help by passing `overview:` to `CLIHelp`.
The overview uses the product summary, examples, and documentation URL; `run --help`
continues to display the full shared reference. Without an overview, top-level help
continues to display that full reference. The update command is shown only when
source updates are configured.
