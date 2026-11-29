# SwiftAgent documentation

Start with the [README](../README.md) to install SwiftAgent, run a mission, create
an agent product, or integrate the engine.

| Reference | Covers |
| --- | --- |
| [Configuration](Configuration.md) | Runtime settings, precedence, harnesses, delivery, and verification |
| [Operations](Operations.md) | Limits, daily schedules, diagnostics, cancellation, and recovery |
| [Build tooling](BuildTooling.md) | Scaffolding, product metadata, embedded missions, and distribution |
| [API](API.md) | Swift package integration, public contracts, and process lifecycle |
| [Source updates](SourceUpdates.md) | Trusted source selection, installation policy, and update guarantees |
| [Testing](Tests.md) | Unit tests, consumer fixtures, and end-to-end checks |
| [Specification](Specs.md) | Authoritative intended behavior and compatibility guarantees |

## Which file do I edit?

| Input | When it is read | Purpose |
| --- | --- | --- |
| `Sources/my-agent/agent.json` | Build | Product name, version, identity, delivery defaults, and optional update source |
| `Sources/my-agent/prompt.md` | Build | Mission embedded in the standalone executable |
| `my-agent.json` in the target workspace | Runtime | Project checks, harness, limits, mission override, and delivery settings |
| `$XDG_CONFIG_HOME/my-agent/config.json` | Runtime | User defaults, normally under `~/.config` |
| Markdown selected by `--prompt` or runtime `prompt` | Runtime | Replacement mission; no product rebuild required |

Build-time changes require rebuilding the product. Runtime CLI options override
repository settings, user settings, and application defaults. Generic SwiftAgent
uses `swift-agent.json` and requires a runtime mission. See the
[example mission](Examples/PROMPT.md) and [example configuration](Examples/swift-agent.json).
