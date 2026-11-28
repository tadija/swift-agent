# SwiftAgent

A Swift package for building autonomous, iterative repository agents.

Supply a Markdown mission; SwiftAgent handles isolated Git worktrees, agent
execution, verification, change delivery, history, cancellation, and scheduling.
Use the generic CLI or build a specialized application with its own identity.

## Install

Building requires Swift, Git, and macOS or Linux.
Install and authenticate one supported agent CLI: Codex,
Claude Code, Pi, OpenCode, or Gemini; alternatively use a configured Ollama server.

```sh
git clone https://github.com/tadija/swift-agent.git
cd swift-agent
swift build -c release --product swift-agent
mkdir -p "$HOME/.local/bin"
cp .build/release/swift-agent "$HOME/.local/bin/"
export PATH="$HOME/.local/bin:$PATH"
swift-agent --version
```

The installed executable needs no source checkout or resource bundle. Builds
include the Git hash in `--version`, falling back to a UTC timestamp without Git
metadata; an explicit `build` in `agent.json` overrides it.

Run `swift-agent update` to rebuild and install from this repository’s `main` branch.
Updates require
Swift, Git, network access, and a writable installation directory. See
[source updates](Docs/SourceUpdates.md) for supported locations and guarantees.

## Run a Markdown mission

```sh
cat > /tmp/documentation.md <<'MISSION'
# Documentation agent
Improve one missing or incorrect usage example.
Check examples against the implementation and preserve public behavior.
MISSION

cd ~/Projects/my-app
swift-agent run --prompt /tmp/documentation.md --count 3 --harness codex
swift-agent status

git diff
```

The default leaves verified file changes in your current checkout without staging
or committing. Each iteration starts a fresh agent; count/time limits are maxima
and repeated empty or failed attempts stop early. The generic executable requires
a mission.

Swift packages use `swift test` automatically. For other projects, configure
verification commands in `swift-agent.json`. Save your mission at the configured
path, relative to the repository root:

```json
{
  "prompt": "missions/documentation.md",
  "verification": ["python3 -m unittest discover -s tests"],
  "maxIterations": 3
}
```

```sh
swift-agent run --duration 1h
swift-agent config --prompt
swift-agent history
swift-agent stop
```

For nightly runs, prepare a local-time schedule with
`swift-agent schedule add --at 00:00 --duration 4h`, then activate it with launchd
or systemd as described in [Operations](Docs/Operations.md). Schedules use the
configured `maxIterations`; the default is one.

Use [the documentation mission](Docs/Examples/PROMPT.md) as a starting point.
[Configuration](Docs/Configuration.md) covers Rust/TypeScript checks, supported
harnesses, native Ollama, custom commands, permissions, identities, and defaults.
Agent tools and checks use your account's privileges; use trusted projects and
commands, or an OS sandbox.

## Choose how changes are delivered

With a mission configured, choose a delivery mode and, optionally, a branch:

```sh
swift-agent run --mode local                         # File changes only (default)
swift-agent run --branch develop --mode commit       # Local commits on develop
swift-agent run --branch develop --mode push         # Commit and push to origin
swift-agent run --mode pr                            # Generate a topic branch and PR
```

Without `--branch`, local mode uses the current branch. Commit and push modes use
an application’s default branch when provided, otherwise the current branch.
PR mode generates a topic branch and targets the starting branch; `--base`
overrides the PR base and `--branch` names the topic branch.
PR delivery requires an authenticated `gh`; it reuses an open PR for the same
head and base. Pushing never forces remote history.

```json
{"mode": "commit", "branch": "agent"}
```

CLI options override project config, user config, and application defaults.
Local mode preserves the index and includes your existing file edits. Committing
on a checked-out branch preserves unrelated edits and refuses overlapping ones.
Local changes on a branch without a checkout are left in a retained worktree.
Commit modes use the agent’s default identity; pass `--identity git` to use your
Git identity. Local mode needs no commit identity configuration.
See [delivery behavior](Docs/Configuration.md#delivery-modes-and-branches).

## Create a custom agent

Start with the generic executable:

```sh
swift-agent init my-agent
cd my-agent
# Customize Sources/my-agent/prompt.md
swift run my-agent --help
swift build -c release
```

The generated package includes `Package.swift`, `README.md`, `.gitignore`, and
`Sources/my-agent/{main.swift,agent.json,prompt.md}`. It starts at version `0.1.0`
with local delivery. Generation is offline; the first build resolves dependencies.
Use `--name "My Agent"`, `--directory ./destination`, and optionally
`--repository https://github.com/example/my-agent` to enable source updates.
The destination must not exist and its parent must already exist.

Scaffolding is available only in the generic CLI. The existing no-argument
`init` command still writes runtime configuration. For manual setup:

Define a product with required target-local `agent.json` metadata and an optional
`prompt.md` mission. `AgentProductPlugin` compiles these inputs into the executable:

```text
Sources/doc-agent/
    main.swift
    prompt.md
    agent.json
```

```json
{"name":"Documentation Agent","version":"1.0.0","executableName":"doc-agent"}
```

Apply the build tool to your executable target:

```swift
plugins: [
    .plugin(name: "AgentProductPlugin", package: "swift-agent")
]
```

The entry point assembles the product and uses the shared CLI:

```swift
import SwiftAgent
import SwiftAgentCLI
#if os(Linux)
import Glibc
#else
import Darwin
#endif

let product = EmbeddedProduct.metadata
let agent = AgentDefinition(name: product.name, executableName: product.executableName,
                            mission: EmbeddedMission.prompt, commitIdentity: product.commitIdentity,
                            defaultMode: product.mode.flatMap(DeliveryMode.init(rawValue:)) ?? .local,
                            defaultBranch: product.branch)
let update = try product.update.map {
    try SourceUpdateConfiguration(repository: $0.repository, reference: $0.reference)
}
exit(AgentCLI.run(agent: agent, version: product.displayVersion, sourceUpdate: update))
```

See [build tooling](Docs/BuildTooling.md) for the complete manifest and metadata
schema. An optional `update` repository enables the shared update command;
omitting `prompt.md` leaves the mission to runtime configuration. Applications can
also construct `AgentDefinition` directly without the plugin.

[Boy Scout Agent](https://github.com/tadija/boy-scout-agent) is a complete example:
its own mission, commit identity, and executable, using the shared engine and CLI
to find small codebase improvements. See [API](Docs/API.md) for library integration.

## Architecture and development

`SwiftAgent` provides the engine and C process support; `SwiftAgentCLI` provides
commands and source updates. The generic `swift-agent` executable and specialized
applications supply their own metadata and missions. There are no external package
dependencies.

- [Specification](Docs/Specs.md) — execution and publication guarantees.
- [Testing](Docs/Tests.md) — library, CLI, build tooling, and consumer checks.

---

`done for fun`
