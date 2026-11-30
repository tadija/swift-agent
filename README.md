# SwiftAgent

You define the mission. SwiftAgent handles the execution.

SwiftAgent is a harness-agnostic Swift framework and CLI for autonomous, iterative
workspace-based agents. Give it a Markdown mission and a harness; it runs bounded
iterations, verifies results, records outcomes, and handles delivery. Work with
ordinary directories, Git repositories, or input/output assignments.

Choose Codex, Claude Code, Pi, OpenCode, Gemini, a custom command, or native Ollama.
There are no external Swift package dependencies.

- **Run** Markdown missions against existing workspaces.
- **Create** independently distributable agent products with `swift-agent init`.
- **Integrate** the shared execution engine into your Swift application.

## Workspace layout and delivery

Mission, layout, and delivery are independent. Layout defaults to `standard`;
delivery defaults to `local`.

| Setting | Choices |
| --- | --- |
| Mission | Markdown selected by `--prompt`, configuration, or an embedded product mission |
| `--layout` | `standard`: existing workspace content; `io`: source material and deliverables |
| `--mode` | `local`: filesystem changes; `git`: Git delivery |
| `--git-action` | `commit` (default), `push`, or `pr` |

```sh
swift-agent run --mode local --prompt mission.md
swift-agent run --mode git --prompt mission.md
swift-agent run --mode git --git-action pr --prompt mission.md
swift-agent run --layout io --mode local --prompt mission.md
swift-agent run --layout io --mode git --prompt mission.md
```

An IO workspace conventionally contains:

```text
my-task/
    mission.md
    input/       # optional source files, including binary files and nested directories
    output/      # independently usable deliverables, created when needed
```

IO preserves input and refines existing output across iterations and runs. Only
output artifacts are delivered; intermediate files are discarded. Binary files and
nested directories are supported.

Ordinary directories execute directly; failed iterations may leave edits behind.
Git workspaces use isolated worktrees for verified delivery, including local mode.
Use Git for stronger isolation, history, and recovery. Git delivery requires an
existing repository with an initial commit.

## Install

Requires Swift on macOS or Linux and a supported harness. Git is optional for
ordinary workspaces. Install and authenticate a coding agent CLI, or
[configure Ollama](Docs/Configuration.md#ollama).

```sh
git clone https://github.com/tadija/swift-agent.git
cd swift-agent
swift build -c release --product swift-agent
mkdir -p "$HOME/.local/bin"
cp "$(swift build -c release --show-bin-path)/swift-agent" "$HOME/.local/bin/"
export PATH="$HOME/.local/bin:$PATH"
swift-agent --version
```

The installed executable needs no source checkout. `swift-agent update` rebuilds
from `main`; see [source updates](Docs/SourceUpdates.md) for details.

## Run a mission

```sh
cat > /tmp/documentation.md <<'MISSION'
# Documentation agent
Improve one missing or incorrect usage example.
Check examples against the implementation and preserve public behavior.
MISSION

cd /path/to/your/repository
swift-agent run --prompt /tmp/documentation.md --harness codex --count 3
git diff
```

Changes stay local by default. Each iteration starts a fresh agent; repeated
empty attempts or failures stop the session early.

Standard Swift workspaces use `swift test` automatically. Configure other checks
in `swift-agent.json`; Git standard layout requires checks or explicit `[]`:

```json
{
  "prompt": "missions/documentation.md",
  "verification": ["python3 -m unittest discover -s tests"],
  "maxIterations": 3
}
```

Save the mission at the configured path, then use `swift-agent run`. CLI options
override configuration.

```sh
swift-agent run --mode git                     # Create local commits
swift-agent run --mode git --git-action pr     # Push a topic branch and open a PR (requires gh)
swift-agent run --count 100 --duration 1h       # Bound repeated work
swift-agent config --prompt                    # Preview the resolved mission and contract
swift-agent status
swift-agent history
swift-agent stop
```

See [configuration](Docs/Configuration.md) for harnesses and checks, and
[operations](Docs/Operations.md) for scheduling and recovery. Harnesses and checks
run with your account's permissions; worktrees are not a filesystem sandbox.

## Create an agent product

```sh
swift-agent init my-agent --name "My Agent"
cd my-agent
# Edit Sources/my-agent/prompt.md to define your mission.
swift run my-agent --help
swift build -c release --product my-agent
mkdir -p "$HOME/.local/bin"
cp "$(swift build -c release --show-bin-path)/my-agent" "$HOME/.local/bin/"
cd /path/to/your/repository
my-agent run
```

The generated package embeds your mission and product metadata in a standalone
executable. Customize `Sources/my-agent/prompt.md` and `agent.json`, then rebuild.
Runtime settings belong in `my-agent.json`.

Add `--repository URL` when scaffolding to enable source updates. `swift-agent init`
without a name creates runtime configuration. See [build tooling](Docs/BuildTooling.md)
for details.

[Boy Scout Agent](https://github.com/tadija/boy-scout-agent) is a specialized product
built on SwiftAgent's shared engine and CLI.

## Integrate in Swift

Add the package dependency and the `SwiftAgent` product to your target:

```swift
.package(url: "https://github.com/tadija/swift-agent.git", .upToNextMinor(from: "0.2.3"))
// In your target's dependencies:
.product(name: "SwiftAgent", package: "swift-agent")
```

```swift
import Foundation
import SwiftAgent

let directory = URL(fileURLWithPath: "/path/to/workspace")
let agent = AgentDefinition(name: "Documentation Agent", executableName: "doc-agent",
                            mission: "Improve one missing usage example.")
let configuration = try Configuration.load(workspace: Workspace(at: directory), agent: agent)
let harness = try Harnesses.select(configuration: configuration, directory: directory)
let records = try Runner(agent: agent).runSession(
    at: directory, configuration: configuration, harness: harness,
    onProgress: { print($0) })
```

The engine is synchronous; run one session per process. [API integration](Docs/API.md)
covers results, custom harnesses, cancellation, and the optional shared `SwiftAgentCLI`.

## Reference and development

- [Documentation](Docs/README.md) — configuration, operations, product tooling, and APIs.
- [Specification](Docs/Specs.md) — intended execution and safety guarantees.
- [Testing](Docs/Tests.md) — complete suite and integration checks on macOS and Linux.

### Reusable and finite missions

```sh
swift-agent missions
swift-agent missions documentation
swift-agent run --mission documentation --harnesses codex,claude --count 6
swift-agent run --mission data-extraction --layout io --count 10
```

The bundled library includes documentation improvement, code review, release notes,
translation, and structured data extraction. IO assignments read `input/` and refine
`output/` across iterations. Provide translation language/schema requirements in input.
Finite missions stop with `completed` only after a completion claim passes verification
and acceptance, including when existing output already fulfills the objective.
Continuous missions retain no-candidate saturation behavior. Configure artifact checks
for stronger completion assurance. Harness rotation is sequential, advances on every
attempt, and restarts with the first harness each session. Custom prompt files and
embedded product missions remain supported. See [configuration](Docs/Configuration.md)
for precedence, criteria, and rotation details.
