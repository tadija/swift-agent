# SwiftAgent

You define the mission. SwiftAgent handles the execution.

SwiftAgent is a zero-dependency native Swift toolkit for bounded, verified workspace
automation. Give the `swag` CLI a Markdown mission and it runs isolated attempts,
verifies results, and delivers accepted changes in Git repositories or ordinary
directories.

Works with Codex, Claude Code, Pi, OpenCode, Antigravity, Copilot, native
[Ollama](Docs/Configuration.md#ollama),
[OpenAI](Docs/Configuration.md#openai-compatible-endpoints),
[Anthropic](Docs/Configuration.md#anthropic-messages-api),
[Gemini](Docs/Configuration.md#gemini-api), or custom CLI tools.
[Install SwiftAgent](Docs/Installation.md) via Homebrew, release binaries, or source.

## Quick start

```sh
cd /path/to/your/project
swag mission documentation
swag run --mission documentation --count 3

swag status
swag history --limit 20 --format json
swag logs --tail 50
swag doctor --check
swag clean --dry-run
```

Changes stay local by default (isolated worktrees in Git repos, direct edits in
ordinary directories). Pass `--stream` for live output, `--verbose` for full commit
messages, `--sandbox workspace|strict|container` to confine execution, or
`swag <command> --help` for all options.

## Missions & workflows

Customize any bundled mission, save workspace settings (`swag.json`), or pick a
workflow mode (`standard`, `io`, `tasks`) and delivery target (`local` or `git`):

```sh
# Customize a mission, preview the prompt, or scaffold workspace config.
swag mission list
swag mission documentation > mission.md
swag run --prompt mission.md --instructions "Focus on setup." --count 3
swag config --prompt
swag init --preset auto

# Deliver to a Git branch, open a PR, or run a full audit & squash into main.
swag run --mission boy-scout --delivery git --count 3 --yolo
swag run --mission documentation --delivery git --branch improvements/docs --identity git
swag run --mission code-review --delivery git --action pr --forge auto
swag run --mission audit --delivery git --action squash --branch feature/next --base main --count 25

# Plan an idea into Markdown tasks, add tasks, and work through the queue.
swag run --mission planning --instructions "Add CSV export with tests."
swag task add "Fix parser edge case" --body "Handle empty lines cleanly."
swag run --mode tasks --count 10

# Refine IO artifacts, rotate harnesses with review, isolate writes, or emit JSONL.
swag run --mission release-notes --mode io --count 5
swag run --mission documentation --count 6 --harness codex,claude --reviewer agy
swag run --mission code-review --sandbox workspace --format jsonl

# Schedule recurring runs with launchd/systemd.
swag schedule add --at 02:00 --days weekdays --duration 2h --mission documentation --count 5
swag schedule install <schedule-id>
```

Save reusable missions in `missions/NAME.md` (`--mission NAME`) and customize
per-harness/reviewer flags via `harnessArgs` in `swag.json`. See
[missions](Docs/Missions.md), [workflows](Docs/Workflows.md),
[configuration](Docs/Configuration.md) ([complete example](Docs/Examples/swag-complete.json),
[JSON Schema](Docs/Schemas/swag.schema.json)), and [operations](Docs/Operations.md).

## Build an agent or embed the engine

Package a mission and defaults into a standalone executable with `AgentProductPlugin`:

```sh
swag init my-agent && cd my-agent
# Edit Sources/my-agent/prompt.md and Sources/my-agent/agent.json.
swift build -c release
```

See [build tooling](Docs/BuildTooling.md), [templates](Docs/Templates.md), and
[Boy Scout Agent](https://github.com/tadija/boy-scout-agent) for a complete product,
or check the [API guide](Docs/API.md) to embed `SwiftAgentKit` directly in your Swift app.

[Documentation](Docs/README.md) · [Configuration](Docs/Configuration.md) · [Specification](Docs/Specs.md) · [Testing](Docs/Tests.md)

---

`done for fun`
