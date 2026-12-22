# SwiftAgent documentation

Start with the [README](../README.md) to install SwiftAgent, run a mission, create
an agent product, or integrate the engine.

| Reference | Covers |
| --- | --- |
| [Installation](Installation.md) | Homebrew, binary downloads, and source builds |
| [Workflows](Workflows.md) | Independent review, JSONL events, persistent tasks, and composition scope |
| [Missions](Missions.md) | Bundled examples, custom Markdown, and finite assignments |
| [Configuration](Configuration.md) | Runtime settings, precedence, harnesses, delivery, and verification |
| [Operations](Operations.md) | Limits, daily schedules, diagnostics, cancellation, and recovery |
| [Build tooling](BuildTooling.md) | Scaffolding, product metadata, embedded missions, and distribution |
| [API](API.md) | Swift package integration, public contracts, and process lifecycle |
| [Source updates](SourceUpdates.md) | Trusted source selection, installation policy, and update guarantees |
| [Testing](Tests.md) | Unit tests, consumer fixtures, and end-to-end checks |
| [Onboarding](Onboarding.md) | Local dev setup, formatting hooks, test commands, and checklist |
| [Security](Security.md) | Workspace trust gates, sandboxing, network/Git guards, and reporting |
| [Specification](Specs.md) | Execution behavior and compatibility guarantees |

## Which file do I edit?

| Input | When it is read | Purpose |
| --- | --- | --- |
| `Sources/my-agent/agent.json` | Build | Product name, version, identity, delivery defaults, and optional update source |
| `Sources/my-agent/prompt.md` | Build | Mission embedded in the standalone executable |
| `my-agent.json` in the target workspace | Runtime | Project checks, harness, limits, mission override, and delivery settings |
| `$XDG_CONFIG_HOME/my-agent/config.json` | Runtime | User defaults, normally under `~/.config` |
| `missions/NAME.md` | Runtime | Reusable workspace mission, shared by products |
| `$XDG_CONFIG_HOME/my-agent/missions/NAME.md` | Runtime | Personal missions in the product namespace |
| `flows/NAME.json` | Runtime | Multi-stage workspace flow, shared by products |
| `$XDG_CONFIG_HOME/my-agent/flows/NAME.json` | Runtime | Personal multi-stage flows in the product namespace |
| Markdown selected by `--mission PATH` or `mission.prompt` | Runtime | Replacement mission; no product rebuild required |

Build-time changes require rebuilding the product. Runtime CLI options override
repository settings, user settings, and application defaults. Generic SwiftAgent
uses `swag.json`; select a mission or use tasks mode. See the
[example missions](Examples/missions.md), [example flows](Examples/flows.md),
[built-in defaults](Examples/swag-defaults.json), and
[complete configuration example](Examples/swag-complete.json).

## Using an agent product

Specialized products use the shared CLI described in these guides. Replace
`swag` in commands and configuration/state paths with the product's
executable name. For example, `doc-agent` uses `doc-agent.json`,
`~/.config/doc-agent/config.json`, and `~/.local/share/doc-agent` (subject to XDG
overrides and any explicit state namespace).

A product can supply an embedded mission, commit identity, delivery, and
default branch. Check its README and `PRODUCT config` for those defaults before
following examples: the generic CLI needs a mission and defaults to local delivery,
while a product may already select a mission and Git commits. Runtime overrides,
harness rotation, review, JSONL output, task queues, and scheduling follow the
same shared rules. `PRODUCT config --prompt` previews the effective assignment;
`PRODUCT run --help` lists the full command reference. Developer scaffolding
(`swag init NAME`) belongs to the generic CLI; product `init` creates runtime
configuration.

- [Templates](Templates.md): compiled Markdown catalogs, product overrides, and placeholders.
- [JSON Schemas](Schemas/swag.schema.json): editor validation schemas for runtime config (`swag.schema.json`), build-time product metadata ([`agent.schema.json`](Schemas/agent.schema.json)), and multi-stage flows ([`flow.schema.json`](Schemas/flow.schema.json)).
