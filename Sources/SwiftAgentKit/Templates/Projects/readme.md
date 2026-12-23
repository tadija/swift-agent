# {{identifier}}

A specialized repository agent built with SwiftAgent. Edit `{{source}}/prompt.md`
to define its objective, priorities, and constraints. Product identity and version
live in `{{source}}/agent.json`.

Requires Swift 6.1+, Git, and macOS 15+ or Linux. Building resolves the SwiftAgent dependency.

```sh
swift run {{identifier}} --help
swift build -c release
mkdir -p "$HOME/.local/bin"
cp "$(swift build -c release --show-bin-path)/{{identifier}}" "$HOME/.local/bin/"
export PATH="$HOME/.local/bin:$PATH"
cd /path/to/your/project
{{identifier}} run
```

Install and authenticate a supported coding agent CLI (or configure Ollama) before running.
Swift packages use `swift test` automatically. For other projects, set `verification`
commands in `{{identifier}}.json` in the target repository. Run `{{identifier}} init` there
to create runtime defaults, and `{{identifier}} doctor` to check setup.
Runtime settings override product defaults; they are separate from build-time `agent.json`.
Changes stay local by default. Ordinary directories need no Git; standard local runs
execute directly and unsuccessful iterations can leave edits. Use Git for stronger isolation
and recovery. Use `--mode io` for source material in `input/` and deliverables in `output/`;
existing output is refined and input is preserved. Mode, task queues, and delivery are independent:
`--tasks` processes finite Markdown assignments in `tasks/`, resuming `tasks/wip/`
before claiming another task. `--reviewer NAME` adds independent evaluation;
`--format jsonl` emits lifecycle events for scripts.
`--delivery git --action commit|push|pr` works with every mode.
The installed executable embeds its mission and metadata and needs no source checkout.
Rebuild after editing the mission or metadata.

{{updates}}

See [SwiftAgent documentation](https://github.com/tadija/swift-agent#readme)
for harnesses, verification, delivery options, and source updates.