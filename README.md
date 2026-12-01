# SwiftAgent

You define the mission. SwiftAgent handles the execution.

SwiftAgent is a Swift framework and CLI for iterative workspace automation.
Give it a Markdown mission: it runs bounded attempts, verifies results, records
outcomes, and delivers accepted changes. Work in a Git repository or an ordinary
directory, refine artifacts, or process a queue of finite tasks.

Choose Codex, Claude Code, Pi, OpenCode, Gemini, native Ollama, or a custom command.
There are no external Swift package dependencies.

## Install

Requires Swift 6.4+ on macOS or Linux and an authenticated coding agent CLI, or
[configured Ollama](Docs/Configuration.md#ollama). Git is required for Git delivery.

```sh
git clone https://github.com/tadija/swift-agent.git
cd swift-agent
swift build -c release

mkdir -p "$HOME/.local/bin"
cp "$(swift build -c release --show-bin-path)/swift-agent" "$HOME/.local/bin/"
export PATH="$HOME/.local/bin:$PATH"

swift-agent --version
```

The installed executable needs no checkout. `swift-agent update` rebuilds from
`main`; see [source updates](Docs/SourceUpdates.md).

## Give it a mission

A mission describes the objective, constraints, and expected result. Built-in
examples cover documentation, code review, release notes, translation, and data
extraction. Run these commands from the workspace you want to improve:

```sh
# Keep the documentation honest.
swift-agent run --mission documentation --count 3

# Turn source material in input/ into release notes in output/.
swift-agent run --mission release-notes --layout io --count 5

# Work through Markdown assignments in tasks/, resuming unfinished work.
swift-agent run --layout tasks --count 10

# Get an independent review and stream lifecycle events for scripts.
swift-agent run --mission code-review --reviewer claude --format jsonl

# Commit accepted changes, push a topic branch, and open a PR (requires gh).
swift-agent run --mission documentation --mode git --git-action pr
```

Changes stay local by default. Git workspaces use isolated worktrees; ordinary
standard/tasks runs edit directly and can retain edits after failure or rejection.
Finite missions stop after verified completion; ongoing missions stop at execution
limits or repeated empty attempts or failures. Tasks move through `tasks/wip/` to
`tasks/done/` after completion and successful delivery; those moves stay unstaged.
See [workflows](Docs/Workflows.md) for review, events, layouts, and recovery.

## Make it yours

Inspect an example, then adapt its Markdown to your project:

```sh
swift-agent missions
swift-agent missions documentation > mission.md
# Edit mission.md, then run your version.
swift-agent run --prompt mission.md --count 3
```

Store reusable missions in `missions/NAME.md` and select them with `--mission NAME`.
Workspace names override user missions under `~/.config/swift-agent/missions/`,
then built-in names. See [missions](Docs/Missions.md) for discovery, completion
criteria, and custom examples.

Configure checks, harnesses, and limits in `swift-agent.json`; CLI options override
settings. Standard/tasks Swift packages use `swift test` automatically. Other Git
standard/tasks workspaces need verification commands or explicit `[]`.
Use `swift-agent config --prompt` to preview the execution contract and mission,
`status` or `history` to inspect work, and `stop` to request cancellation.
Harnesses and checks run with your account's permissions; worktrees are not a sandbox.
See [configuration](Docs/Configuration.md) and [operations](Docs/Operations.md).

To distribute a specialized agent, run `swift-agent init my-agent`, edit the
generated `Sources/my-agent/prompt.md`, and build it. [Build tooling](Docs/BuildTooling.md)
covers product identity and distribution; [Boy Scout Agent](https://github.com/tadija/boy-scout-agent)
is a working example. Embed the same engine in a Swift application with the
`SwiftAgent` library; see [API integration](Docs/API.md).

[Documentation](Docs/README.md) · [Specification](Docs/Specs.md) · [Testing](Docs/Tests.md)

---

`done for fun`
