# Testing SwiftAgent

Requires Swift 6.4+, Git, and macOS or Linux.

```sh
SWIFT_AGENT_INTEGRATION_TESTS=1 swift test --parallel --num-workers 4
sh Tests/Integration/build-tool-smoke.sh
sh Tests/Integration/build-stamp-smoke.sh
sh Tests/Integration/scaffolding-smoke.sh
sh Tests/Integration/package-consumer-smoke.sh
sh Tests/Integration/source-update-smoke.sh
swift build -c release --product swift-agent
mkdir -p /tmp/swift-agent-bin
cp .build/release/swift-agent /tmp/swift-agent-bin/
sh Tests/Integration/generic-cli-smoke.sh /tmp/swift-agent-bin/swift-agent
sh Tests/Integration/cli-commands-smoke.sh /tmp/swift-agent-bin/swift-agent
sh Tests/Integration/delivery-smoke.sh /tmp/swift-agent-bin/swift-agent
sh Tests/Integration/workspace-smoke.sh /tmp/swift-agent-bin/swift-agent
sh Tests/Integration/missions-smoke.sh /tmp/swift-agent-bin/swift-agent
```

`swift test` skips the two opt-in clean-build fixtures: automatic Swift-package
verification and real source updates through a tag, branch, and commit. The full
command above includes both. Tests use local Git repositories, temporary directories, fake
harnesses, simulated Ollama conversations, and mock HTTP transport. No live
models, paid APIs, installed agent CLIs, or Ollama server are needed.

## Library and CLI coverage

`SwiftAgentTests` covers Git isolation, ref integrity, process termination, limits,
checks, protected paths, prompts, configuration, history, recovery, scheduling,
harness selection, and Ollama tools. `SwiftAgentPublicTests` imports only the
public engine to verify independent product integration.
`HistoryCompatibilityTests` covers omitted/null legacy metadata, current-format
round trips, invalid records, status/history/prompt access, continued runs and
interruption recovery using existing history.

`HarnessSelectionTests` checks built-in argument mappings and detection in both
permission modes, including Ollama configuration. `cli-commands-smoke.sh` tests
actual process arguments, working directories, CLI/configuration precedence,
validation, and operational commands. Regression checks cover configuration source
paths and misspellings, XDG base-directory handling, doctor setup failures,
scaffolding diagnostics on stderr, session summaries, and windows expiring during setup. `generic-cli-smoke.sh` covers explicit
missions, count/time flags, commits, history, schedules, and update help without
network access.

## Build tooling and consumers

`BuildToolTests` covers metadata validation (including optional commit identities), SemVer, mission encoding,
deterministic generation, and unchanged-output timestamps.
It also verifies that automatic stamps respect explicit build overrides while
standalone metadata generation remains unstamped by default.
`build-tool-smoke.sh` builds targets with and without an embedded mission
without runtime dependencies. It tests input and generator-source rebuilds,
optional mission addition/removal, Unicode and escaping, missing/invalid inputs, arbitrary generator input filenames,
and I/O failures.
It checks timestamp fallback, consuming-repository hashes, Git-only rebuilds,
and switching between explicit and automatic stamps. `build-stamp-smoke.sh`
covers packed refs, linked worktrees, unchanged-output timestamps, and archives
nested inside another Git repository.

`package-consumer-smoke.sh` builds an independent package with `AgentProductPlugin`. It checks optional source update support, then installs the binary,
removes its inputs and build tree, and verifies an isolated documentation commit,
a no-op, runtime mission replacement, and runtime overrides of the declared commit identity.

## Source updates

`SourceUpdaterTests` covers configuration, revision selection, symlinks,
permissions, locks, failure preservation, invalid artifacts, validation and
replacement failures, cancellation, SIGTERM interruption, and resource cleanup.
Local tag, branch, and commit fixtures exercise real Swift release builds.

`source-update-smoke.sh` copies SwiftAgent into a disposable local Git repository,
points that copy's metadata to itself, installs it, and invokes the actual
`swift-agent update` command before the CLI smoke tests. It fetches no external
repository. Permission tests skip under privileged users; run them unprivileged
to exercise directory permission errors.

CI uses the preinstalled Swift toolchain on `xcode-27` and the official
`swift:6.4-noble` container on `ubuntu-24.04`, without downloading a custom
toolchain. The macOS runner produces ARM64 artifacts. CI installs the release
executable outside the checkout and packages it as a workflow artifact. Product-specific tests
belong in the consuming application's repository.

## Delivery modes

`DeliveryTests` checks local snapshots and index preservation, repeated local
iterations, retained worktrees, checked-out branch commits, explicit branch
adoption, non-forced pushes, remote failure recovery, and PR creation/reuse.
PR commands are stubbed and Git remotes are disposable local repositories.
`delivery-smoke.sh` exercises all four modes through the installed CLI, including
a fake `gh`; it sends no real PRs and requires no GitHub credentials.

`scaffolding-smoke.sh` generates a package, substitutes a local dependency for pre-release testing, builds it, and checks standalone identity, mission, and command ownership after deleting its sources.

## Workspace and IO coverage

`WorkspaceTests` covers ordinary-directory execution and partial failures, canonical
Git actions, IO with local and Git delivery, repeated binary-output refinement,
input preservation, output-only publication, ignored source/output, path overrides,
empty input, nested/empty directories, and symlink rejection. Push uses local bare
remotes; PR calls are mocked. Public API and metadata tests cover independent layout
and action defaults and programmatic IO use. `workspace-smoke.sh` exercises actual
CLI parsing, ordinary workspaces, repeated IO delivery, all Git actions, diagnostics,
status, and history without contacting a remote service.

### Release verification

Validated on macOS arm64 with `SWIFT_AGENT_INTEGRATION_TESTS=1 swift test --parallel
--num-workers 4`: all 135 tests passed, including the external Swift-package
fixture. All nine integration smoke scripts passed: build tooling, build stamps,
scaffolding, independent package consumer, source updates, generic CLI, CLI commands,
delivery, and workspace/IO. Git pushes used disposable local bare repositories;
GitHub PR calls used fixtures. Linux and live harness services were not exercised.


## Mission library, rotation, and completion

`MissionExecutionTests` covers catalog discovery, custom/named/embedded resolution,
criteria replacement, configuration round trips, deterministic rotation after failures,
session restart, multi-iteration IO completion, unchanged verified completion, failed
verification, rejected input mutations, and accepted local/Git completion. Continuous
missions ignore completion markers. `missions-smoke.sh` exercises the actual CLI with
custom and Claude stand-ins, a bundled finite IO assignment, history provenance, and
continuous no-candidate saturation. No live model service is required.

Validated on macOS arm64 for the mission-library changes with
`SWIFT_AGENT_INTEGRATION_TESTS=1 swift test --parallel --num-workers 4`: all 142 tests
passed. Representative smoke checks passed for missions/rotation/finite IO/continuous
behavior, generic CLI, CLI commands, delivery, workspace/IO, scaffolding, and independent
package consumption. Harnesses were deterministic stand-ins; no live model services
were exercised. Linux was not exercised locally.


## Test runtime and CI timing

Real source-update builds use the same `SWIFT_AGENT_INTEGRATION_TESTS=1` opt-in as
external Swift-package verification. Unit tests for update arguments, atomic replacement,
failures, and cancellation still run by default. The full CI suite retains all coverage.
The source-update smoke test builds a debug seed executable, then exercises the actual
updater's release build. Detailed CLI command checks run once against the packaged
release CLI; the updated executable still runs the generic CLI smoke checks.

To collect per-test durations locally:

```sh
swift test --parallel --num-workers 4 --xunit-output /tmp/swift-agent-tests.xml
SWIFT_AGENT_INTEGRATION_TESTS=1 swift test --parallel --num-workers 4 --xunit-output /tmp/swift-agent-full-tests.xml
```

CI uploads these XML timings even when tests fail and cancels superseded runs on the
same ref. Compare job queue time separately from step execution time: a long wait for
a macOS runner cannot be addressed by shortening test bodies. Timing comparisons
should use the same toolchain, worker count, integration flag, and warm/cold build state.

## Personal missions, review, events, and tasks

`MissionDiscoveryTests` verifies workspace/user/bundled precedence, explicit
prompts, shadowed completion criteria, deterministic listing, and invalid files.
It also checks unified text/criteria/provenance resolution, shared workspace
missions across products, and clearing embedded product criteria.
`ReviewExecutionTests` covers verified acceptance, rejection, malformed/process
failures, reviewer edits, cancellation/timeouts, ignored IO source material, and
direct-workspace limitations. `TasksTests` covers ordered local/Git execution,
resumption, limits, cancellation, review rejection, unchanged completion,
queue locking, overwrite refusal, successful pushes, failed pushes, and final
transition failures. Existing history/public API tests continue to run unchanged.

The installed CLI check uses only Swift/Foundation and local executable fixtures:

```sh
swift Tests/Integration/workflows-smoke.swift /absolute/path/to/swift-agent
```

It verifies actual discovered mission origins, clean JSONL stdout and identifiers,
review verdicts, task order, empty queues, rejection, resumption, and structured
startup errors. CI runs it against the release executable. No live models or
external services are used. Sequential mission composition is intentionally deferred;
see [workflow scope](Workflows.md#sequential-mission-composition).

The complete opt-in suite for these changes passed on macOS arm64: 161 tests,
zero failures, including real Swift-package verification and source-update fixtures.
Linux behavior is covered by CI configuration and was not exercised locally.

Release verification also passed all eleven smoke checks: build tooling, build
stamps, scaffolding, independent package consumption, source updates, generic CLI,
CLI commands, delivery, workspace/IO, missions, and the new workflow check.
Reviewer fixtures use the shared harness protocol and disposable workspaces;
no live model execution is used.

The refinement pass retained 161 passing tests with the full integration flag,
plus a release build and eight representative smoke checks: generic CLI, CLI
commands, delivery, workspace/IO, missions, workflows, scaffolding, and independent
package consumption. Workspace mission discovery now uses visible `missions/`;
reviewer tests stay independent of adapter-specific command rewrites.
