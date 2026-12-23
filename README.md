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

Customize any bundled mission, save workspace settings (`swag.json`), or combine
work sources (`--mission`, `--tasks`, `--flow`), workspace shapes (`--mode standard|io`),
and delivery targets (`--delivery local|git`):

```sh
# Setup & missions — scaffold workspace config, inspect/customize missions, or preview the prompt.
swag init --preset auto
swag mission list
swag mission audit
swag mission code-review > review.md
swag run --mission review.md --instructions "Focus on error handling." --count 3
swag config --prompt

# Delivery & Git — commit on a branch, open a PR, or squash onto base.
swag run --mission boy-scout --delivery git --branch improvements/core --identity git --count 3 --yolo
swag run --mission code-review --delivery git --action pr --forge auto --count 3
swag run --mission audit --delivery git --action squash --branch feature/audit --base main
swag squash --branch feature/next --into develop --identity git --harness claude

# Task queue — plan an idea into Markdown tasks and work through the queue.
swag run --mission planning --instructions "Add CSV export with tests."
swag task list
swag task add "Fix parser edge case" --body "Handle empty lines cleanly."
swag run --tasks --count 10

# Multi-stage flows — chain stages (e.g. assess -> implement -> refine -> finalize -> squash).
swag flow list
swag flow audit > flows/my-audit.json
swag run --flow audit --branch feature/next --base main
swag run --flow plan-and-build --branch feature/csv --base main --instructions "Add CSV export with tests."

# IO mode, native providers, harness rotation, review, sandboxing, and schedules.
swag run --mission release-notes --count 5
swag run --mission translation --harness gemini --gemini-model gemini-2.5-pro
swag run --mission data-extraction --harness codex,claude --reviewer agy --format jsonl
swag run --tasks --mode io --count 5
swag run --mission boy-scout --sandbox strict --stream --verbose --count 5
swag schedule add --at 02:00 --days weekdays --duration 2h --mission boy-scout --count 5 --sandbox workspace
swag schedule install <schedule-id>
```

Save reusable missions in `missions/NAME.md` (`--mission NAME`), multi-stage flows in
`flows/NAME.json` (`--flow NAME`), and per-harness/reviewer flags via `harnessArgs` in
`swag.json`. See [missions](Docs/Missions.md) ([examples](Docs/Examples/missions.md)),
[workflows & flows](Docs/Workflows.md) ([examples](Docs/Examples/flows.md),
[schema](Docs/Schemas/flow.schema.json)), [configuration](Docs/Configuration.md)
([complete example](Docs/Examples/swag-complete.json),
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

[Documentation](Docs/README.md) · [Configuration](Docs/Configuration.md) · [Specification](Docs/Specs.md) · [Testing](Docs/Tests.md) · [Onboarding](Docs/Onboarding.md) · [Security](Docs/Security.md)

---

`done for fun`
