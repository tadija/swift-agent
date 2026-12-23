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

Use `Scripts/verify.sh` as the single local verification entrypoint mirroring `.github/workflows/test.yml`:

```sh
# Fast inner loop: strict format lint + parallel unit tests (offline)
sh Scripts/verify.sh --quick

# PR/branch CI parity: format lint, DocC catalog check, unit tests, debug CLI, and 7 core smoke suites
sh Scripts/verify.sh

# Release CI parity: adds SWIFT_AGENT_INTEGRATION_TESTS=1, release CLI, and all 11 smoke suites
sh Scripts/verify.sh --full
```

`Scripts/verify.sh` also accepts `--workers N` (default `4`), `--xunit-output PATH`, and `--dry-run` (to preview the exact commands).

For targeted iteration without the full script, run the unit test suite directly (parallelized, completely offline):

```sh
swift test --parallel --num-workers 4
```

Include opt-in clean-build integration fixtures (`SwiftAgentTests`):

```sh
SWIFT_AGENT_INTEGRATION_TESTS=1 swift test --parallel --num-workers 4
```

See [Testing](Tests.md) for individual smoke suites, test timings, and coverage details.

## Development checklist

- Keep `SwiftAgentKit` free of third-party runtime dependencies.
- Add or update unit tests (and integration smoke checks when CLI or delivery behavior changes).
- When adding or changing configuration, flow, or `agent.json` settings, update the matching files under `Docs/Schemas/`, `Docs/Examples/`, and `Docs/` — `ConfigurationTests` and `FlowTests` assert schema and example parity automatically.
- Run `sh Scripts/verify.sh --quick` during iteration and `sh Scripts/verify.sh` (or `--full` for release, plugin, or updater changes) before submitting.
- For security boundaries and trust model details, see [Security](Security.md).
