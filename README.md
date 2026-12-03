# SwiftAgent

You define the mission. SwiftAgent handles the execution.

SwiftAgent is a Swift framework and CLI for iterative workspace automation.
Give it a Markdown mission: it runs bounded attempts, verifies results, records
outcomes, and delivers accepted changes. Use it in a Git repository or an ordinary
directory to improve a project, refine artifacts, or process a queue of tasks.

Choose Codex, Claude Code, Pi, OpenCode, Gemini, native Ollama, or a custom command.
There are no external Swift package dependencies.

## Install

Precompiled archives are available for macOS ARM64/Intel and Linux ARM64/x86-64.
See [binary installation](Docs/Releases.md) for downloads, checksum verification,
and runtime requirements. Install and authenticate a supported coding agent CLI,
or [configure Ollama](Docs/Configuration.md#ollama), before running a mission.

To build from source, install Swift 6.4+ on macOS or Linux:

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
from `main`; see [source updates](Docs/SourceUpdates.md).

## Run your first mission

Run from the workspace you want to improve. Inspect a built-in mission,
then give it up to three attempts:

```sh
cd /path/to/your/project
swift-agent missions documentation
swift-agent run --mission documentation --count 3
```

Changes stay local by default. Git workspaces use isolated worktrees; ordinary
standard/tasks runs edit directly and can retain edits after failure or rejection.
Standard/tasks Swift packages use `swift test` automatically. Other Git
standard/tasks workspaces need verification commands or explicit `[]` in
`swift-agent.json`. Harnesses and checks run with your account's permissions;
worktrees are not a sandbox.

Inspect the result and recorded outcomes:

```sh
swift-agent status
swift-agent history
```

Finite missions stop after verified completion. Ongoing missions stop at execution
limits or repeated empty attempts or failures. Use `swift-agent stop` to request
cancellation. See [operations](Docs/Operations.md) for monitoring and recovery.

## Write your own mission

A mission describes the objective, constraints, and expected result. Start with a
built-in example and adapt its Markdown:

```sh
swift-agent missions
swift-agent missions documentation > mission.md
# Edit mission.md for your project.
swift-agent run --prompt mission.md --count 3
```

Store reusable missions in `missions/NAME.md` and select them with `--mission NAME`.
Workspace missions take precedence over user missions in
`~/.config/swift-agent/missions/`, then built-in missions. See
[missions](Docs/Missions.md) for discovery, completion criteria, and examples.

Configure checks, harnesses, and limits in `swift-agent.json`; CLI options override
settings. Run `swift-agent init` to generate runtime defaults and
`swift-agent config --prompt` to preview the execution contract and mission.
See [configuration](Docs/Configuration.md) for available settings.

## Choose a workflow

Layout controls the work being processed; delivery controls how accepted changes
are saved. Both work with any mission.

```sh
# Refine deliverables in output/ using source material in input/.
swift-agent run --mission release-notes --layout io --count 5

# Process Markdown assignments in tasks/, resuming unfinished work first.
swift-agent run --layout tasks --count 10

# Commit accepted changes to a chosen branch using your Git identity.
swift-agent run --mission documentation --mode git --branch improvements/docs --identity git

# Push a topic branch and open a pull request (requires gh).
swift-agent run --mission documentation --mode git --action pr

# Rotate executors and independently review their changes.
swift-agent run --mission documentation --count 6 --harnesses codex,claude --reviewer claude

# Stream lifecycle events for scripts.
swift-agent run --mission code-review --format jsonl
```

Tasks move through `tasks/wip/` to `tasks/done/` after completion and successful
delivery; those moves stay unstaged. See [workflows](Docs/Workflows.md) for layouts,
review, events, and a [rotation and review configuration](Docs/Workflows.md#configure-rotation-and-review).

## Build a reusable agent

Package a mission and product defaults into a specialized executable:

```sh
swift-agent init my-agent
cd my-agent
# Edit Sources/my-agent/prompt.md and Sources/my-agent/agent.json.
swift build -c release
```

The executable embeds its mission and metadata. Build-time `agent.json` defines
its name, version, delivery defaults, and optional update source; runtime settings
in the target workspace override those defaults. See [build tooling](Docs/BuildTooling.md)
and [using an agent product](Docs/README.md#using-an-agent-product).
[Boy Scout Agent](https://github.com/tadija/boy-scout-agent) is a working example.

Use the `SwiftAgentKit` library and `import SwiftAgentKit` for both engine and CLI APIs.
Embed the engine in a Swift application with the same library;
see [API integration](Docs/API.md).

[Documentation](Docs/README.md) · [Specification](Docs/Specs.md) · [Testing](Docs/Tests.md)

---

`done for fun`
