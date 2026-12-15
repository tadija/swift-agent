# SwiftAgent

You define the mission. SwiftAgent handles the execution.

SwiftAgent is a native Swift toolkit for workspace automation. Give the `swag` CLI
a Markdown mission: it runs bounded attempts, verifies results, and delivers
accepted changes. Improve a project, refine artifacts, or process queued tasks in
a Git repository or an ordinary directory.

Choose Codex, Claude Code, Pi, OpenCode, Gemini, Antigravity, Copilot,
native [Ollama](Docs/Configuration.md#ollama), [OpenAI](Docs/Configuration.md#openai-compatible-endpoints), or [Anthropic](Docs/Configuration.md#anthropic-messages-api), or any custom tools. 
The toolkit has no external Swift package dependencies.

[Install SwiftAgent](Docs/Installation.md) with Homebrew, a binary download, or a source build.

## Run your first mission

Run from your workspace. Inspect a built-in mission, give it up to three attempts,
and review the results:

```sh
cd /path/to/your/project
swag mission documentation
swag run --mission documentation --count 3

swag status
swag history --limit 20 --format json
swag doctor --check
```

Changes stay local by default—isolated worktrees in Git repos, direct edits in
ordinary directories. Pass `--verbose` to print full per-iteration commit
messages, `--stream` to stream live harness/provider output, `--sandbox workspace|strict|container`
to confine execution, or run `swag <command> --help` for full options.
See [configuration](Docs/Configuration.md) (and
[swag-complete.json](Docs/Examples/swag-complete.json)) for checks and delivery,
and [operations](Docs/Operations.md) for monitoring, schedules, and recovery.

## Guide the mission

A mission describes the objective, constraints, and expected result. Use a built-in
mission or adapt its Markdown:

```sh
# Explore missions and customize one.
swag mission list
swag mission documentation > mission.md
# Edit mission.md for your project.
swag run --prompt mission.md --count 3

# Add guidance or preview the effective prompt.
swag run --mission documentation --instructions "Focus on setup and troubleshooting."
swag config --prompt

# Generate workspace configuration (or use a language preset) and stop an active run.
swag init --preset auto
swag stop
```

Save reusable missions in `missions/NAME.md` and select them with `--mission NAME`.
Finite missions can stop after verified completion; ongoing missions run until
execution limits or repeated empty attempts or failures. See
[missions](Docs/Missions.md) for discovery and completion criteria, and
[configuration](Docs/Configuration.md) for saved settings and CLI overrides.

## Choose a workflow

Mode selects the work to process; delivery selects how accepted changes are saved.

```sh
# Refine output artifacts or manage and run queued Markdown assignments.
swag run --mission release-notes --mode io --count 5
swag task add "Fix parser edge case" --body "Handle empty lines cleanly."
swag task list
swag run --mode tasks --count 10

# Commit to a chosen branch or open a pull/merge request (GitHub via gh, GitLab via glab).
swag run --mission documentation --delivery git --branch improvements/docs --identity git
swag run --mission documentation --delivery git --action pr --forge auto

# Rotate executors, review changes, isolate writes, or stream lifecycle events.
swag run --mission documentation --count 6 --harness codex,claude --reviewer gemini
swag run --mission code-review --sandbox workspace --format jsonl

# Schedule daily or weekday runs with native launchd/systemd timers.
swag schedule add --at 02:00 --days weekdays --duration 2h --mission documentation --count 5
swag schedule install <schedule-id>
swag schedule status
swag schedule logs <schedule-id> --tail 50
```

See [workflows](Docs/Workflows.md) for IO directories, task queues, independent
review, and structured events.

## Build a reusable agent

Package a mission and product defaults into a specialized executable:

```sh
swag init my-agent
cd my-agent
# Edit Sources/my-agent/prompt.md and Sources/my-agent/agent.json.
swift build -c release
```

The executable embeds its mission, metadata, and templates. See
[build tooling](Docs/BuildTooling.md) for product defaults and
[templates](Docs/Templates.md) for customization.
[Boy Scout Agent](https://github.com/tadija/boy-scout-agent) is a working example.

Use `SwiftAgentKit` to embed the engine or CLI in a Swift application.
See [API integration](Docs/API.md) and [using an agent product](Docs/README.md#using-an-agent-product).

[Documentation](Docs/README.md) · [Specification](Docs/Specs.md) · [Testing](Docs/Tests.md)

---

`done for fun`
