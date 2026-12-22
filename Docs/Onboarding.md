# Onboarding & local development

Quick setup and verification guide for working on SwiftAgent (`SwiftAgentKit`, `swag`, and `AgentProductPlugin`).

## Prerequisites

- **Swift 6.1+** (Swift 6.4 recommended) on macOS or Linux
- **Git** (used by tests and worktree isolation)
- No live model accounts, API keys, or external CLIs are required to run the test suite.

## Local setup

Enable the repository's pre-commit hook so staged Swift files are checked with `swift format` automatically:

```sh
git config core.hooksPath .githooks
```

## Formatting & linting

All Swift code follows `.swift-format` (128-column limit). Format and verify zero lint warnings before committing:

```sh
swift format format --in-place --recursive Package.swift Sources Tests Plugins
swift format lint --strict --recursive Package.swift Sources Tests Plugins
```

## Running tests

Run the full unit test suite (parallelized, completely offline):

```sh
swift test --parallel --num-workers 4
```

Include opt-in clean-build integration fixtures (`SwiftAgentTests`):

```sh
SWIFT_AGENT_INTEGRATION_TESTS=1 swift test --parallel --num-workers 4
```

Build the release CLI and run integration smoke suites (see [Testing](Tests.md) for full details):

```sh
swift build -c release --product swag
mkdir -p /tmp/swag-bin && cp .build/release/swag /tmp/swag-bin/

sh Tests/Integration/generic-cli-smoke.sh /tmp/swag-bin/swag
sh Tests/Integration/cli-commands-smoke.sh /tmp/swag-bin/swag
sh Tests/Integration/delivery-smoke.sh /tmp/swag-bin/swag
sh Tests/Integration/workspace-smoke.sh /tmp/swag-bin/swag
sh Tests/Integration/missions-smoke.sh /tmp/swag-bin/swag
swift Tests/Integration/workflows-smoke.swift /tmp/swag-bin/swag
sh Tests/Integration/scaffolding-smoke.sh /tmp/swag-bin/swag
sh Tests/Integration/build-tool-smoke.sh
sh Tests/Integration/build-stamp-smoke.sh
sh Tests/Integration/package-consumer-smoke.sh
sh Tests/Integration/source-update-smoke.sh
```

## Development checklist

- Keep `SwiftAgentKit` free of third-party runtime dependencies.
- Add or update unit tests (and integration smoke checks when CLI or delivery behavior changes).
- When adding or changing configuration, flow, or `agent.json` settings, update the matching files under `Docs/Schemas/`, `Docs/Examples/`, and `Docs/` — `ConfigurationTests` and `FlowTests` assert schema and example parity automatically.
- Ensure `swift format lint --strict` and `swift test --parallel --num-workers 4` pass with zero warnings or failures.
- For security boundaries and trust model details, see [Security](Security.md).
