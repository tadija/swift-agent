# Testing SwiftAgent

Requires Swift 6.1+, Git, and macOS or Linux.

Run local verification through `Scripts/verify.sh`, which mirrors `.github/workflows/test.yml` in a single command:

```sh
sh Scripts/verify.sh --quick   # format lint + unit test suite
sh Scripts/verify.sh           # PR CI parity: format lint, DocC check, unit tests, debug CLI, core smoke suites
sh Scripts/verify.sh --full    # release CI parity: adds integration tests, release CLI, and all smoke suites
```

Pass `--workers N` to override the default 4 test workers, `--xunit-output PATH` to record JUnit XML timings, or `--dry-run` to print the planned commands without running them.

To run individual checks directly (equivalent to `sh Scripts/verify.sh --full` plus manual staging):

```sh
SWIFT_AGENT_INTEGRATION_TESTS=1 swift test --parallel --num-workers 4
sh Tests/Integration/build-tool-smoke.sh
sh Tests/Integration/build-stamp-smoke.sh
sh Tests/Integration/scaffolding-smoke.sh
sh Tests/Integration/package-consumer-smoke.sh
sh Tests/Integration/source-update-smoke.sh
swift build -c release --product swag
mkdir -p /tmp/swag-bin
cp .build/release/swag /tmp/swag-bin/
sh Tests/Integration/generic-cli-smoke.sh /tmp/swag-bin/swag
sh Tests/Integration/cli-commands-smoke.sh /tmp/swag-bin/swag
sh Tests/Integration/delivery-smoke.sh /tmp/swag-bin/swag
sh Tests/Integration/workspace-smoke.sh /tmp/swag-bin/swag
sh Tests/Integration/missions-smoke.sh /tmp/swag-bin/swag
swift Tests/Integration/workflows-smoke.swift /tmp/swag-bin/swag
```

`swift test` skips the two opt-in clean-build fixtures: automatic Swift-package
verification and real source updates through a tag, branch, and commit. `Scripts/verify.sh --full`
(and the explicit commands above) includes both. Tests use local Git repositories, temporary directories, fake
harnesses, simulated Ollama conversations, and mock HTTP transport. No live
models, paid APIs, installed agent CLIs, or Ollama server are needed.

## Library and CLI coverage

`SwiftAgentTests` covers Git isolation, ref integrity, process termination, limits,
checks, protected paths, prompts, grouped configuration and deep merging, history indexing and pruning,
recovery, scheduling, sandboxing, harness selection, native Ollama/OpenAI/Anthropic/Gemini streaming and tool loops,
multi-stage flows, and atomic squash delivery. `SwiftAgentPublicTests` imports only the
public engine to verify independent product integration. It runs concurrent workspaces,
cancels a single session, consumes typed events and checks that rotating task executors
receive independent review before their tasks move to the done directory.


`HarnessSelectionTests` checks built-in argument mappings and detection in both
permission modes, including Ollama and OpenAI configuration. `cli-commands-smoke.sh` tests
actual process arguments, working directories, CLI/configuration precedence,
`init --preset`, `history --limit`, `doctor --check`, `schedule add` run flags,
`run --flow` and `flow status`, `clean`, `completion`, `run --sandbox workspace`,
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
`swag update` command before the CLI smoke tests. It fetches no external
repository. Permission tests skip under privileged users; run them unprivileged
to exercise directory permission errors.

CI uses the preinstalled Swift toolchain on `xcode-27` and the official
`swift:6.4-noble` container on `ubuntu-24.04`, without downloading a custom
toolchain. The macOS runner produces ARM64 artifacts. CI installs the release
executable outside the checkout and packages it as a workflow artifact. Product-specific tests
belong in the consuming application's repository. Keep metadata/mission/default
assertions and a small installed-product smoke test there; shared Git fixtures,
review, JSONL, task, rotation, and stopping regressions stay in this suite.

## Delivery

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
remotes; PR calls are mocked. Public API and metadata tests cover independent mode
and action defaults and programmatic IO use. `workspace-smoke.sh` exercises actual
CLI parsing, ordinary workspaces, repeated IO delivery, all Git actions, diagnostics,
status, and history without contacting a remote service.

## Mission library, rotation, and completion

`MissionExecutionTests` covers catalog discovery, custom/named/embedded resolution,
criteria replacement, configuration round trips, deterministic rotation after failures,
session restart, multi-iteration IO completion, unchanged verified completion, failed
verification, rejected input mutations, and accepted local/Git completion. Continuous
missions ignore completion markers. `missions-smoke.sh` exercises the actual CLI with
custom and Claude stand-ins, a bundled finite IO assignment, history provenance, and
continuous no-candidate saturation. No live model service is required.

## Test runtime and CI timing

Real source-update builds use the same `SWIFT_AGENT_INTEGRATION_TESTS=1` opt-in as
external Swift-package verification. Unit tests for update arguments, atomic replacement,
failures, and cancellation still run by default. The full CI suite retains all coverage.
The source-update smoke test builds a debug seed executable, then exercises the actual
updater's release build. Detailed CLI command checks run once against the packaged
release CLI; the updated executable still runs the generic CLI smoke checks.

To collect per-test durations locally:

```sh
swift test --parallel --num-workers 4 --xunit-output /tmp/swag-tests.xml
SWIFT_AGENT_INTEGRATION_TESTS=1 swift test --parallel --num-workers 4 --xunit-output /tmp/swag-full-tests.xml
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

`workflows-smoke.swift` verifies discovered mission origins, JSONL stdout and
identifiers, review verdicts, task order, empty queues, `task list|add|retry|skip`, rejection, resumption,
and structured startup errors against the installed release executable.
Reviewer fixtures use disposable workspaces; no live models or external services
are used. `FlowTests` and `AuditAndSquashTests` cover multi-stage flow discovery,
validation, sequential stage execution, `AUDIT.md` archiving, and atomic squash delivery;
see [multi-stage flows](Workflows.md#multi-stage-flows).

The mission CLI check also verifies that a single CLI harness overrides configured
rotation before detection, and that explicit criteria permit unchanged verified
completion. The workflow check ensures project instructions do not leak into JSONL.
Prompt tests compare previews with actual Git and ordinary IO harness prompts.

## Release verification

Run `sh Scripts/verify.sh --full` against the release candidate. Record
the toolchain, platform, test totals, failures/skips, and smoke-check results in
the release report rather than keeping historical results in this guide.
Local fixtures exercise Git pushes and PR behavior without external publication.
Linux, alternate architectures, and live harness services require their own checks;
a passing local fixture does not verify them.

## Swift formatting

The repository uses `swift format` with four-space indentation and a 128-column
limit configured in `.swift-format`. Format and check Swift files with:

```sh
swift format format --in-place --recursive Package.swift Sources Tests Plugins
swift format lint --strict --recursive Package.swift Sources Tests Plugins
```

To enforce formatting locally before committing, enable the repository's pre-commit hook:

```sh
git config core.hooksPath .githooks
```

## Continuous integration

Branch pushes and pull requests run unit tests plus the core CLI, workspace,
mission, delivery, workflow, and scaffolding smoke checks on macOS and Linux.
Release validation enables external integration tests and runs the remaining
build-tool, package-consumer, and source-update smoke checks against release
builds before binary packaging and publication.

Template coverage checks canonical embedded bytes, invalid identifiers and placeholders,
literal substitution, product execution/review, report precedence, and scaffolding.
The build-tool smoke test checks compiled product overrides, incremental edits,
invalid override diagnostics, and binaries running without source files.
