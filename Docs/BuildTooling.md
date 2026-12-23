# Declarative agent products

Create a specialized agent with an executable entry point and required target-local `agent.json`
metadata plus an optional `prompt.md` mission. Neither input is runtime configuration or a bundled resource.

```text
Package.swift
Sources/doc-agent/
    main.swift
    prompt.md
    agent.json
```

## Complete package

Requires Swift 6.1+, macOS 15+ or Linux:

```swift
// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "DocumentationAgent", platforms: [.macOS(.v15)], products: [.executable(name: "doc-agent", targets: ["doc-agent"])],
    dependencies: [.package(name: "swift-agent", path: "../swift-agent")],
    targets: [
        .executableTarget(
            name: "doc-agent", dependencies: [.product(name: "SwiftAgentKit", package: "swift-agent")],
            exclude: ["prompt.md", "agent.json"], plugins: [.plugin(name: "AgentProductPlugin", package: "swift-agent")])
    ])
```

`exclude` suppresses SwiftPM's unhandled-file warnings; the plugin reads the named
paths directly. Do not declare these files as resources. This example uses an adjacent SwiftAgent checkout. Generated manifests use a release version.
While developing against an unreleased API, point that dependency at the local checkout.


`Sources/doc-agent/agent.json`:

```json
{
  "name": "Documentation Agent",
  "version": "1.0.0",
  "executableName": "doc-agent",
  "delivery": "local",
  "mode": "standard",
  "gitAction": "commit",
  "gitBranch": "doc-agent/project",
  "gitIdentity": "Documentation Agent <documentation@localhost>",
  "update": {"repository": "https://github.com/your-organization/doc-agent"}
}
```

`Sources/doc-agent/prompt.md`:

```markdown
# Documentation agent
Improve one missing or incorrect usage example.
Check examples against the implementation and preserve public behavior.
```

`Sources/doc-agent/main.swift`:

```swift
import SwiftAgentKit

#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

let product = EmbeddedProduct.metadata
let agent = AgentDefinition(
    name: product.name, executableName: product.executableName, mission: EmbeddedMission.prompt,
    gitIdentity: product.gitIdentity, delivery: product.delivery.flatMap(Delivery.init(rawValue:)) ?? .local,
    gitBranch: product.gitBranch, gitAction: product.gitAction.flatMap(GitAction.init(rawValue:)) ?? .commit,
    mode: product.mode.flatMap(ExecutionMode.init(rawValue:)) ?? .standard,
    tasks: product.tasks ?? false)
let update = try product.update.map { try SourceUpdateConfiguration(repository: $0.repository, reference: $0.reference) }
exit(await AgentCLI.run(agent: agent, version: product.displayVersion, sourceUpdate: update))
```

The entry point maps plain generated metadata into CLI configuration. Adding or
removing `update` in JSON enables or disables the shared update command. The
generator has no runtime library dependency. See [source updates](SourceUpdates.md)
for installation policies and operational guarantees. Namespace and policy defaults
are configured through `AgentDefinition`.

```sh
swift build -c release --product doc-agent
# Copy the executable from `swift build -c release --show-bin-path` into your PATH.
doc-agent --version                         # Documentation Agent 1.0.0 (<build>)
cd /path/to/project
doc-agent run --harness codex
doc-agent run --mission /path/to/other.md    # replaces the embedded default
```

Harness selection, schedules, checks, runtime mission paths and iteration settings
belong in `doc-agent.json` / global runtime configuration or CLI flags. See
[configuration](Configuration.md). `agent.json` is build-time identity, `prompt.md`
is the mission, and `main.swift` assembles the product. Repository/global mission
paths override the embedded mission; the execution contract always applies.

## Unified plugin and generated APIs

`AgentProductPlugin` is the public SwiftPM build-tool product. It always invokes
metadata generation from required target-local `agent.json`. When `prompt.md`
exists, it independently invokes mission generation. Each command declares its
own input, executable generator and Swift output in the plugin work directory.
A prebuild command refreshes the build stamp on every build without modifying
source files. It uses the consuming package's Git checkout, not the dependency's.

| Input | Requirement | Generated API |
| --- | --- | --- |
| `agent.json` | Required | `EmbeddedProduct.metadata: EmbeddedProduct.Metadata` |
| `prompt.md` | Optional | `EmbeddedMission.prompt: String` |
| `Templates/**/*.md` | Optional | `EmbeddedTemplates.overrides: [String: String]` |

Generated declarations are internal to the consuming target and depend only on
the Swift standard library. Metadata contains `name`, `version`, `executableName`
(`String`), `build`, `delivery`, `mode`, `gitAction`, `gitBranch`, and `gitIdentity` (`String?`), optional `tasks` (`Bool?`), optional `update: EmbeddedProduct.Update?`, and
computed `displayVersion`: `"name version"` or `"name version (build)"`.
Metadata has no mission, harness/session configuration, or machine path. The plugin
fills an omitted build identifier automatically; the standalone generator remains
deterministic unless its automatic-build delivery is explicitly requested.

A product without an embedded mission uses the same plugin:

```swift
.executableTarget(
    name: "MetadataOnly", exclude: ["agent.json"], plugins: [.plugin(name: "AgentProductPlugin", package: "swift-agent")])
```

Omit `prompt.md` and construct `AgentDefinition` without its `mission` argument.
No `EmbeddedMission` declaration is generated. SwiftAgent's generic executable
uses this configuration and requires a runtime mission. A present but empty, blank or
invalid UTF-8 `prompt.md` is an error. Mission-only plugin targets are unsupported:
all plugin consumers must declare product metadata. Products that construct their
own definitions and pass mission/version strings directly can omit the plugin.

For a working specialized application, see
[Boy Scout Agent](https://github.com/tadija/boy-scout-agent). It supplies its own
mission and product identity while using the shared CLI, engine, and updater.

## Metadata schema

The JSON object has three required fields and eight optional fields. Unknown keys
are rejected to catch misspellings and accidental runtime settings.

| Field | Type | Meaning and validation |
| --- | --- | --- |
| `name` | String, required | Display name; nonblank, no control characters. Unicode, quotes and backslashes are preserved. |
| `version` | String, required | Semantic Version, including optional prerelease/build identifiers; no leading `v` or surrounding whitespace. |
| `build` | String or null, optional | Explicit build/provenance identifier, such as a commit ID or CI build number. Nonblank, no control characters; omission/null uses the short Git hash, or a UTC timestamp when Git metadata is unavailable. |
| `executableName` | String, required | CLI/config/namespace stem; ASCII letters, digits, hyphens and underscores, nonempty. |
| `delivery` | String or null, optional | Application delivery default: `local` or `git`. Omission/null uses the engine's `local` default. |
| `mode` | String or null, optional | `standard` (default) or `io`. |
| `tasks` | Boolean or null, optional | `true` to enable queued Markdown task execution by default (`false` when omitted). |
| `gitAction` | String or null, optional | `commit` (default), `push`, or `pr`. |
| `gitBranch` | String or null, optional | Application default branch for commit/push and naming prefix for generated PR branches. Nonempty without whitespace, controls, or a leading hyphen; Git validates the complete ref at runtime. |
| `gitIdentity` | String or null, optional | Default author and committer: `Name <email>` or `git`. Omission/null preserves the identity derived by `AgentDefinition`; control characters and malformed identities fail generation. |
| `update` | Object or null, optional | Trusted `repository` URL and optional `reference` (default `main`). Generated as plain data; no runtime dependency. |

For example, an explicit `"build": "5475660"` produces
`Swift Agent 0.2.0 (5475660)` while retaining `version == "0.2.0"` and
`build == "5475660"` as separate typed values. Explicit build values take precedence.
When `build` is omitted or null, the plugin supplies the consuming package's
`git rev-parse --short=7 HEAD`. Without usable Git metadata it falls back to a UTC
timestamp formatted as `yyyyMMddHHmmss`, for example `20261128193000`.
A hash identifies the committed revision; it does not include uncommitted changes.

The stamp is generated under `.build` on every build, so branch switches,
commits, detached HEADs, packed refs, and linked worktrees cannot leave a stale
hash. An unchanged hash does not rewrite the generated file. Without Git metadata,
the timestamp changes with the build time; use an explicit `build` for reproducible
archive builds. No environment-variable override or source-file mutation is needed.

For example, a product can declare `"delivery": "git", "gitAction": "commit", "gitBranch": "doc-agent"` and map
`product.delivery`, `product.gitAction`, and `product.gitBranch` to the corresponding
`AgentDefinition` defaults.
The generated delivery is a validated optional string; convert it with
`product.delivery.flatMap(Delivery.init(rawValue:)) ?? .local`. Runtime
CLI/project/user settings override these application defaults.

Release tooling should read the version from `agent.json` and tag the
corresponding commit. The name/executable values must agree with the
package's executable product and installer destination; SwiftPM cannot infer that
mapping for arbitrary targets. Pass generated `product.gitIdentity` to
`AgentDefinition(gitIdentity:)` as shown above. Repository/global runtime
`git.identity` settings and `--identity` still override that product default.
`build` records artifact provenance and has no effect on the author of agent commits.

## Implementation and build guarantees

`TemplateGenerator` and `ProductMetadataGenerator` are executable tool targets.
Each is a standalone Foundation-only Swift source with no engine/CLI dependency.
The metadata parser, SemVer rules, renderer and writer have no knowledge of a
package, an agent mission, SwiftAgent APIs, or `agent.json`. The plugin alone
selects that conventional filename. The executable accepts explicit paths:

```sh
swift run --package-path /path/to/swift-agent ProductMetadataGenerator product.json /tmp/EmbeddedProduct.swift
swift run --package-path /path/to/swift-agent TemplateGenerator --mission mission.md /tmp/EmbeddedMission.swift
```

`ProductMetadataGenerator` also accepts `--automatic-build` after the output path.
This flag references `EmbeddedBuild.stamp`, which the plugin generates separately.
Without that flag, missing/null `build` remains nil and no companion source is needed.

These tool targets are implementation details rather than a separately versioned
general-purpose tooling package. The fixed simple schema and generated type names
are intentionally small; arbitrary schema configuration is out of scope.

UTF-8 byte literals preserve Unicode, line endings, multiline Markdown, quotes,
backslashes and Swift interpolation syntax. Empty/blank or invalid UTF-8 missions
fail. JSON is decoded/validated before writing output. Identical inputs yield
identical source; unchanged output is not rewritten. The standalone generators
perform no Git lookup or clock access. The plugin separately generates a stamp
from Git or the current UTC time and supplies it through `EmbeddedBuild.stamp`;
metadata generation uses that value only when no explicit build is declared.
No network request, absolute source path or tracked generated file enters the output.
SwiftPM tracks each input and its executable generator, rerunning generation when
either changes. Missing metadata or invalid present inputs fail the build with diagnostics.
Adding or removing the optional mission changes the generated source set.

Installed executables need neither original input nor generated sources, checkout,
resource bundles, generators, Git metadata, or SwiftAgent installation. Git/project
toolchains and a harness remain requirements for running agent sessions. Default
Linux builds also require compatible Swift/Foundation shared runtime libraries on
the destination machine; include them in your distribution environment or install
a compatible Swift toolchain. The plugin embeds product inputs and does not change
SwiftPM's linker or runtime deployment policy. Builds
require a Swift toolchain and initial dependency resolution; a remote package
fetch naturally needs network unless cached.

## Schema evolution

Changing supported values in a product's `agent.json` requires rebuilding that
product, not releasing SwiftAgent. Adding keys or changing generation/validation
rules requires a SwiftAgent release before remote-package consumers can use them.
Use a local path dependency to test unreleased tooling. Keep published versions
immutable and resolve consumers to a release that supports their declared schema.
Unknown keys are intentionally rejected; arbitrary runtime configuration does not
belong in this build-time declaration.

## Agent project scaffolding

`swag init my-agent` is the recommended starting point for a specialized
agent. Optional `--name`, `--directory`, and `--repository` configure its display
name, destination, and source updater. `swag init --help` describes the
interface. No arguments retains runtime configuration creation for compatibility.
Specialized products retain that runtime configuration command but do not expose scaffolding.

The generic executable opts in with its embedded product version; generated
manifests use that version as an up-to-next-minor remote SwiftAgent requirement.
There is no separate template version constant.
Templates are compiled into SwiftAgentKit and need no resources or network.
Generated metadata starts at 0.1.0, omits a build stamp (the plugin supplies it),
and uses local delivery. An optional update repository uses the existing metadata
schema and defaults to main. The editable mission describes objectives only.

Generation validates inputs, writes into a temporary sibling directory, and moves
it into place only after all six files are complete. Existing destinations,
including empty directories and symlinks, are refused. The parent must exist.
No Git initialization, builds, commits, or remote operations occur during init.

Generated products continue to own their embedded Markdown mission and defaults.
They inherit mission selection, rotation, and completion through SwiftAgentKit;
no new product metadata keys or generated strategies are required. Finite products
can pass `completion:` to `AgentDefinition`, or configure runtime criteria.
Keep specialized mission text in the product. For an IO product, set `"mode": "io"`
in its generated `agent.json` and describe completion in its prompt and runtime criteria.


Task queue execution is enabled independently of `ExecutionMode` via `"tasks": true`
in product metadata and the generated entry point's `tasks: product.tasks ?? false`
mapping. Reviewer selection, personal mission paths, and `tasks.dir` belong in runtime
configuration. The shared CLI exposes review and JSONL events to existing products
without new entry-point arguments.

See [embedded Markdown templates](Templates.md) for the catalog layout, product overrides,
placeholder schemas, and filesystem precedence.
