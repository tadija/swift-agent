import XCTest
@testable import SwiftAgentKit

final class RunnerTests: RepositoryTestCase {
    func testExpiredDeadlineDoesNotInvokeHarness() async throws {
        let config = try Configuration.load(workspace: Workspace(at: checkout), agent: .testAgent)
        let records = try await Runner(agent: .testAgent).execute(
            RunRequest(
                directory: checkout, configuration: config, dataDirectory: data, deadline: Date(timeIntervalSinceNow: -1)),
            harnesses: [
                FakeHarness { _ in
                    XCTFail("Expired session invoked harness")
                    return self.success()
                }
            ]
        ).records
        XCTAssertTrue(records.isEmpty)
        try assertNoCommit()
    }

    func testStopWithoutActiveSessionIsRejected() async throws {
        XCTAssertThrowsError(try Runner(agent: .testAgent).stop(at: checkout))
    }

    func testSessionStopsAtSaturation() async throws {
        var config = try Configuration.load(workspace: Workspace(at: checkout), agent: .testAgent)
        config.limits.maxIterations = 100
        let records = try await Runner(agent: .testAgent).execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: [FakeHarness(action: { _ in self.success() })]
        ).records
        XCTAssertEqual(records.count, 2)
        XCTAssertTrue(records.allSatisfy { $0.outcome == .noCandidate })
        try assertNoCommit()
    }

    func testSessionCountUsesFreshWorktrees() async throws {
        var config = try Configuration.load(workspace: Workspace(at: checkout), agent: .testAgent)
        config.limits.maxIterations = 2
        var seen: Set<URL> = []
        let records = try await Runner(agent: .testAgent).execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: [
                FakeHarness(action: { cwd in
                    seen.insert(cwd)
                    try self.write("value.txt", UUID().uuidString, at: cwd)
                    return self.success()
                })
            ]
        ).records
        XCTAssertEqual(Set(records.map(\.sessionID)).count, 1)
        XCTAssertTrue(records.allSatisfy { $0.harness == "fake" })
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(records.filter { $0.outcome == .committed }.count, 2)
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "3")
    }

    func testSuccessPreservesDirtyCheckoutAndProducesExactlyOneCommit() async throws {
        let head = try git(["rev-parse", "HEAD"])
        try write("value.txt", "user staged\n")
        try git(["add", "value.txt"])
        try write("value.txt", "user unstaged\n")
        try write("personal.txt", "untracked\n")
        let status = try git(["status", "--porcelain"])
        let index = try git(["diff", "--cached"])
        var progress: [String] = []
        let record = try await Runner(agent: .testAgent).run(
            at: checkout,
            harness: FakeHarness { cwd in
                let active = try XCTUnwrap(Runner(agent: .testAgent).status(at: self.checkout, dataDirectory: self.data))
                XCTAssertEqual(active.phase, "Harness")
                XCTAssertEqual(try String(contentsOf: cwd.appendingPathComponent("value.txt"), encoding: .utf8), "before\n")
                try self.write("value.txt", "after\n", at: cwd)
                return self.success()
            }, dataDirectory: data, onProgress: { progress.append($0) })
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertNotNil(record.commit)
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "2")
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try git(["status", "--porcelain"]), status)
        XCTAssertEqual(try git(["diff", "--cached"]), index)
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "user unstaged\n")
        XCTAssertEqual(try Runner(agent: .testAgent).status(at: checkout, dataDirectory: data)?.commit, record.commit)
        XCTAssertTrue(try git(["log", "-1", "--format=%s", record.branch]).hasPrefix("swag: "))
        let phases = ["Setup", "Baseline", "Harness", "Review", "Verification", "Publication", "Cleanup"]
        XCTAssertEqual(progress, phases.map { $0 == "Harness" ? "Harness [fake]…" : $0 + "…" })
        let timings = record.phaseSeconds
        XCTAssertEqual(Set(timings.keys), Set(phases))
        XCTAssertTrue(timings.values.allSatisfy { $0 >= 0 && $0.isFinite })
        XCTAssertLessThanOrEqual(timings.values.reduce(0, +), try XCTUnwrap(record.finished).timeIntervalSince(record.started))
        XCTAssertNil(record.phase)
        XCTAssertEqual(try Runner(agent: .testAgent).status(at: checkout, dataDirectory: data)?.phaseSeconds, timings)
    }

    func testCommitIdentitiesSetAuthorAndCommitterWithoutChangingGitConfig() async throws {
        let inheritedAuthor = ProcessInfo.processInfo.environment["GIT_AUTHOR_NAME"]
        for (index, identity) in ["Swift Agent <swag@localhost>", "Custom Scout <custom@example.invalid>", "git"].enumerated() {
            var config = try Configuration.load(workspace: Workspace(at: checkout), agent: .testAgent)
            if index != 0 { config.git.identity = identity }
            config.git.branch = "identity-\(index)"
            let record = try await Runner(agent: .testAgent).run(
                at: checkout, configuration: config,
                harness: FakeHarness { cwd in
                    XCTAssertEqual(ProcessInfo.processInfo.environment["GIT_AUTHOR_NAME"], inheritedAuthor)
                    try self.write("value.txt", "identity change\n", at: cwd)
                    return self.success()
                }, dataDirectory: data)
            XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
            let expected = identity == "git" ? "SwiftAgent Test <test@example.invalid>" : identity
            XCTAssertEqual(
                try git(["show", "-s", "--format=%an <%ae>|%cn <%ce>", try XCTUnwrap(record.commit)]), expected + "|" + expected
            )
            XCTAssertEqual(try git(["config", "user.name"]), "SwiftAgent Test")
            XCTAssertEqual(try git(["config", "user.email"]), "test@example.invalid")
        }
    }

    func testCommitIdentityConfigAndValidation() async throws {
        try write("swag.json", #"{"git":{"identity":"Config Scout <config@example.invalid>"}}"#)
        let loaded = try Configuration.load(workspace: Workspace(at: checkout), agent: .testAgent)
        XCTAssertEqual(loaded.git.identity, "Config Scout <config@example.invalid>")
        XCTAssertEqual(try loaded.commitEnvironment()["GIT_AUTHOR_EMAIL"], "config@example.invalid")
        for identity in [
            "", "Scout", "<email>", "Scout <>", "Scout <a b>", "Scout <a> trailing", "Scout\nOther <email>", "Scout <a\0b>",
            "Scout <<email>>",
        ] {
            var config = Configuration(agent: .testAgent)
            config.git.identity = identity
            XCTAssertThrowsError(try config.validate(), identity)
        }
        var config = Configuration(agent: .testAgent)
        config.git.identity = "git"
        XCTAssertEqual(try config.commitEnvironment(), [:])
    }

    func testBaselineAndVerificationCanBeConfiguredOrSkippedIndependently() async throws {
        let before = "test $(cat value.txt) = before"
        let after = "test $(cat value.txt) = after"
        for (index, commands) in [([], [after]), ([before], []), ([], []), ([before], [after])].enumerated() {
            var config = Configuration(agent: .testAgent)
            config.git.branch = "checks-\(index)"
            config.baseline = commands.0
            config.verification = commands.1
            let record = try await Runner(agent: .testAgent).run(
                at: checkout, configuration: config,
                harness: FakeHarness { cwd in
                    try self.write("value.txt", "after\n", at: cwd)
                    return self.success()
                }, dataDirectory: data)
            XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
            XCTAssertEqual(record.baselineChecks.map(\.command), commands.0)
            XCTAssertEqual(record.checks.map(\.command), commands.1)
            XCTAssertTrue((record.baselineChecks + record.checks).allSatisfy { $0.status == 0 })
            XCTAssertEqual(record.phaseSeconds["Baseline"] == nil, commands.0.isEmpty)
            XCTAssertEqual(record.phaseSeconds["Verification"] == nil, commands.1.isEmpty)
        }
    }

    func testExplicitEmptyVerificationOverridesSwiftDetectionAndDefaultsBaselineToEmpty() async throws {
        try write("Package.swift", "Not a Swift manifest; explicit [] must prevent swift test\n")
        try write("swag.json", #"{"verification":[]}"#)
        try git(["add", "."])
        try git(["commit", "-m", "Configure skipped tests"])
        let record = try await run { cwd in
            try self.write("value.txt", "after\n", at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertTrue(record.baselineChecks.isEmpty)
        XCTAssertTrue(record.checks.isEmpty)
    }

    func testSkippingCommandsKeepsProtectedPathGuards() async throws {
        try write("swag.json", #"{"baseline":[],"verification":[],"workspace":{"protectedPaths":[".env"]}}"#)
        try git(["commit", "-am", "Skip commands"])
        let record = try await run { cwd in
            try self.write(".env", "fixture-not-a-secret", at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .rejected)
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "2")
        XCTAssertEqual(try git(["branch", "--list", "swag/project"]), "")
    }

    func testHarnessFailureDoesNotCommitAndCleansWorktree() async throws {
        let record = try await run { cwd in
            try self.write("value.txt", "after\n", at: cwd)
            return CommandResult(status: 1, output: "failure", timedOut: false)
        }
        XCTAssertEqual(record.outcome, .harnessFailed)
        XCTAssertNotNil(record.phaseSeconds["Harness"])
        XCTAssertNotNil(record.phaseSeconds["Cleanup"])
        XCTAssertNil(record.phaseSeconds["Verification"])
        XCTAssertNil(record.phase)
        try assertNoCommit()
    }

    func testVerificationFailureDoesNotCommit() async throws {
        let record = try await run { cwd in
            try self.write("value.txt", "", at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .verificationFailed)
        XCTAssertEqual(record.baselineChecks.first?.status, 0)
        XCTAssertNotEqual(record.checks.first?.status, 0)
        try assertNoCommit()
    }

    func testPreexistingFailureCanBeFixed() async throws {
        try write("value.txt", "")
        try git(["commit", "-am", "Introduce failure"])
        let record = try await run { cwd in
            try self.write("value.txt", "fixed\n", at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertNotEqual(record.baselineChecks.first?.status, 0)
        XCTAssertEqual(record.checks.first?.status, 0)
    }

    func testAgentCommitIsRejected() async throws {
        let record = try await run { cwd in
            try self.write("value.txt", "agent\n", at: cwd)
            try self.git(["commit", "-am", "Forbidden agent commit"], at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .rejected)
        try assertNoCommit()
    }

    func testTimeoutDoesNotCommit() async throws {
        let record = try await run { _ in CommandResult(status: 9, output: "", timedOut: true) }
        XCTAssertEqual(record.outcome, .timedOut)
        try assertNoCommit()
    }

    func testCancellationDoesNotCommit() async throws {
        let record = try await run { cwd in
            try self.write("value.txt", "after\n", at: cwd)
            CLISignals.requested = 1
            return self.success()
        }
        XCTAssertEqual(record.outcome, .cancelled)
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "1")
        CLISignals.requested = 0
        let store = try StateStore(repository: Workspace(at: checkout), dataDirectory: data)
        let partial = store.directory.appendingPathComponent("worktree-" + record.id).appendingPathComponent("value.txt")
        XCTAssertEqual(try String(contentsOf: partial, encoding: .utf8), "after\n")
    }

    func testMissingVerificationDefaultsToNoChecksForNonSwiftProjects() async throws {
        try FileManager.default.removeItem(at: checkout.appendingPathComponent("swag.json"))
        try git(["commit", "-am", "Remove configuration"])
        let record = try await run { cwd in
            try self.write("value.txt", "after\n", at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertTrue(record.baselineChecks.isEmpty)
        XCTAssertTrue(record.checks.isEmpty)
    }

    func testBaselineMutationIsRejected() async throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.verification = ["printf generated >> value.txt"]
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: configuration, harness: FakeHarness { _ in self.success() }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .rejected)
        try assertNoCommit()
    }

    func testFinalVerificationMutationIsRejected() async throws {
        // The baseline is read-only; the changed content triggers a side effect in the final check.
        var config = Configuration(agent: .testAgent)
        config.verification = ["if grep -q after value.txt; then printf mutated >> value.txt; fi"]
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "after\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .rejected)
        try assertNoCommit()
    }

    func testHarnessLaunchErrorIsRecordedAsHarnessFailure() async throws {
        let record = try await run { _ in throw AgentError.message("fake harness disappeared") }
        XCTAssertEqual(record.outcome, .harnessFailed)
        XCTAssertTrue(record.detail?.contains("disappeared") == true)
        try assertNoCommit()
    }

    func testFinalVerificationCannotRelyOnIgnoredHarnessArtifacts() async throws {
        try write(".gitignore", "local-input.txt\n")
        try git(["add", ".gitignore"])
        try git(["commit", "-m", "Ignore local input"])
        let baseline = try git(["rev-parse", "HEAD"])

        var config = Configuration(agent: .testAgent)
        config.verification = ["test $(cat value.txt) = before || test -f local-input.txt"]
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "after\n", at: cwd)
                try self.write("local-input.txt", "local input\n", at: cwd)
                return self.success()
            }, dataDirectory: data)

        XCTAssertEqual(record.outcome, .verificationFailed, record.detail ?? "")
        XCTAssertEqual(try git(["rev-list", "--all", "-1"]), baseline)
        XCTAssertTrue(try git(["branch", "--list", record.branch]).isEmpty)
        XCTAssertEqual(try git(["worktree", "list", "--porcelain"]).components(separatedBy: "worktree ").count, 2)
    }

    func testTokenBudgetStopsSessionOnceCumulativeUsageReachesMaxTokens() async throws {
        var config = Configuration(agent: .testAgent)
        config.verification = []
        config.limits.maxIterations = 5
        config.limits.maxTokens = 1000
        let count = Box(0)
        struct UsageHarness: HarnessAdapter {
            let name = "usage-fixture"
            let counter: Box<Int>
            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult {
                counter.value += 1
                try Data("iter-\(counter.value)\n".utf8).write(to: cwd.appendingPathComponent("value.txt"))
                return CommandResult(
                    status: 0, output: "Update iteration \(counter.value)", timedOut: false,
                    usage: TokenUsage(inputTokens: 450, outputTokens: 100, turns: 1))
            }
        }
        let result = try await Runner(agent: .testAgent).execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: [UsageHarness(counter: count)])
        XCTAssertEqual(result.stopReason, .tokenBudget)
        XCTAssertEqual(result.records.count, 2)
    }
}

private final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
