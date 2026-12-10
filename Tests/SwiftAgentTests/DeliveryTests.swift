import XCTest
@testable import SwiftAgentKit

final class DeliveryTests: RepositoryTestCase {
    private func config(_ delivery: Delivery, action: GitAction = .commit, branch: String? = nil) -> Configuration {
        var configuration = Configuration(agent: .testAgent)
        configuration.delivery = delivery
        configuration.git.action = action
        configuration.git.branch = branch
        configuration.verification = ["test -s value.txt"]
        return configuration
    }

    private func edit(_ text: String = "after\n") -> FakeHarness {
        FakeHarness { cwd in
            try self.write("value.txt", text, at: cwd)
            return self.success()
        }
    }

    private func remote() throws -> URL {
        let remote = temporary.appendingPathComponent("remote.git")
        try git(["init", "--bare", remote.path])
        try git(["remote", "add", "origin", remote.path])
        return remote
    }

    func testGenericAndApplicationDefaults() throws {
        XCTAssertEqual(Configuration().delivery, .local)
        XCTAssertNil(Configuration().git.branch)
        let agent = AgentDefinition(
            name: "Example Agent", executableName: "example-agent", mission: "Improve the fixture", delivery: .git,
            gitBranch: "example-agent")
        XCTAssertEqual(Configuration(agent: agent).delivery, .git)
        XCTAssertEqual(Configuration(agent: agent).git.action, .commit)
        var configuration = Configuration(agent: agent)
        configuration.verification = ["test -s value.txt"]
        let record = try Runner(agent: agent).run(
            at: checkout, configuration: configuration, harness: edit(), dataDirectory: data)
        XCTAssertEqual(record.outcome, "committed", record.detail ?? "")
        XCTAssertEqual(record.branch, "example-agent")
        XCTAssertEqual(try git(["show", "HEAD:value.txt"]), "before")
    }

    func testLocalPreservesIndexAndSeesExistingEditsWithoutCreatingCommits() throws {
        try write("value.txt", "staged\n")
        try git(["add", "value.txt"])
        try write("value.txt", "unstaged\n")
        try write("personal.txt", "personal\n")
        let index = try Data(contentsOf: checkout.appendingPathComponent(".git/index"))
        let record = try Runner(agent: .testAgent).run(
            at: checkout, configuration: config(.local),
            harness: FakeHarness { cwd in
                XCTAssertEqual(try String(contentsOf: cwd.appendingPathComponent("value.txt"), encoding: .utf8), "unstaged\n")
                XCTAssertEqual(
                    try String(contentsOf: cwd.appendingPathComponent("personal.txt"), encoding: .utf8), "personal\n")
                try self.write("value.txt", "unstaged\nagent addition\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, "changed", record.detail ?? "")
        XCTAssertNil(record.commit)
        XCTAssertEqual(record.branch, "main")
        XCTAssertEqual(try Data(contentsOf: checkout.appendingPathComponent(".git/index")), index)
        XCTAssertEqual(
            try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "unstaged\nagent addition\n")
        XCTAssertEqual(try git(["show", ":value.txt"]), "staged")
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "1")
    }

    func testLocalIterationsContinueFromPreviousFileChanges() throws {
        var configuration = config(.local)
        configuration.limits.maxIterations = 3
        let records = try Runner(agent: .testAgent).execute(
            RunRequest(directory: checkout, configuration: configuration, dataDirectory: data), harnesses: [edit()]
        ).records
        XCTAssertEqual(records.map(\.outcome), ["changed", "no_candidate", "no_candidate"])
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "1")
    }

    func testLocalOtherBranchLeavesChangesInRetainedWorktree() throws {
        let record = try Runner(agent: .testAgent).run(
            at: checkout, configuration: config(.local, branch: "develop"), harness: edit(), dataDirectory: data)
        XCTAssertEqual(record.outcome, "changed", record.detail ?? "")
        let directory = URL(fileURLWithPath: try XCTUnwrap(record.checkout))
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("value.txt"), encoding: .utf8), "after\n")
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "before\n")
        XCTAssertEqual(try git(["symbolic-ref", "--short", "HEAD"], at: directory), "develop")
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "1")
    }

    func testLocalRejectsConcurrentDestinationEdits() throws {
        let record = try Runner(agent: .testAgent).run(
            at: checkout, configuration: config(.local),
            harness: FakeHarness { cwd in
                try self.write("value.txt", "agent\n", at: cwd)
                try self.write("value.txt", "concurrent\n")
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, "rejected")
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "concurrent\n")
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "1")
    }

    func testCommitCurrentBranchPreservesUnrelatedStagedAndUnstagedEdits() throws {
        try write("other.txt", "original\n")
        try git(["add", "other.txt"])
        try git(["commit", "-m", "Other file"])
        try write("other.txt", "staged\n")
        try git(["add", "other.txt"])
        try write("other.txt", "unstaged\n")
        let staged = try git(["diff", "--cached"])
        let unstaged = try git(["diff"])
        let record = try Runner(agent: .testAgent).run(
            at: checkout, configuration: config(.git, action: .commit, branch: "main"), harness: edit(), dataDirectory: data)
        XCTAssertEqual(record.outcome, "committed", record.detail ?? "")
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), record.commit)
        XCTAssertEqual(try git(["diff", "--cached"]), staged)
        XCTAssertEqual(try git(["diff"]), unstaged)
        XCTAssertEqual(try git(["show", "HEAD:other.txt"]), "original")
        XCTAssertEqual(try git(["show", "HEAD:value.txt"]), "after")
    }

    func testCommitRefusesOverlappingUserEdits() throws {
        try write("value.txt", "user work\n")
        let head = try git(["rev-parse", "HEAD"])
        let record = try Runner(agent: .testAgent).run(
            at: checkout, configuration: config(.git, action: .commit, branch: "main"), harness: edit(), dataDirectory: data)
        XCTAssertEqual(record.outcome, "rejected", record.detail ?? "")
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "user work\n")
    }

    func testExplicitExistingBranchNeedsNoForce() throws {
        try git(["branch", "develop"])
        let record = try Runner(agent: .testAgent).run(
            at: checkout, configuration: config(.git, action: .commit, branch: "develop"), harness: edit(), dataDirectory: data)
        XCTAssertEqual(record.outcome, "committed", record.detail ?? "")
        XCTAssertEqual(record.branch, "develop")
        XCTAssertEqual(try git(["show", "develop:value.txt"]), "after")
        XCTAssertEqual(try git(["show", "HEAD:value.txt"]), "before")
    }

    func testPushModeUsesNormalPushAndNeverCallsGitHub() throws {
        let remote = try remote()
        let runner = Runner(agent: .testAgent)
        runner.pullRequests.command = { _, _, _ in
            XCTFail("Push delivery must not invoke gh");
            return self.success()
        }
        let record = try runner.run(
            at: checkout, configuration: config(.git, action: .push, branch: "main"), harness: edit(), dataDirectory: data)
        XCTAssertEqual(record.outcome, "pushed", record.detail ?? "")
        XCTAssertEqual(try git(["--git-dir=" + remote.path, "rev-parse", "main"]), record.commit)
    }

    func testPRGeneratesTopicBranchAndReusesExistingPullRequest() throws {
        _ = try remote()
        let runner = Runner(agent: .testAgent)
        var created = 0
        var topic: String?
        runner.pullRequests.command = { args, _, _ in
            if args == ["auth", "status"] { return self.success() }
            XCTAssertTrue(args.contains("--base"))
            XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--base")) + 1], "main")
            topic = args[try XCTUnwrap(args.firstIndex(of: "--head")) + 1]
            if args.prefix(2) == ["pr", "list"] {
                return CommandResult(
                    status: 0, output: created == 0 ? "[]" : "[{\"url\":\"https://github.com/fixture/repo/pull/1\"}]",
                    timedOut: false)
            }
            XCTAssertEqual(Array(args.prefix(2)), ["pr", "create"])
            let body = URL(fileURLWithPath: args[try XCTUnwrap(args.firstIndex(of: "--body-file")) + 1])
            XCTAssertTrue(try String(contentsOf: body, encoding: .utf8).contains("Verification: 1 checks passed."))
            created += 1
            return CommandResult(status: 0, output: "https://github.com/fixture/repo/pull/1\n", timedOut: false)
        }
        var configuration = config(.git, action: .pr)
        configuration.limits.maxIterations = 2
        var iteration = 0
        let records = try runner.execute(
            RunRequest(directory: checkout, configuration: configuration, dataDirectory: data),
            harnesses: [
                FakeHarness { cwd in
                    iteration += 1
                    try self.write("value.txt", "iteration \(iteration)\n", at: cwd)
                    return self.success()
                }
            ]
        ).records
        XCTAssertEqual(records.map(\.outcome), ["pr_opened", "pr_opened"])
        XCTAssertEqual(created, 1)
        XCTAssertTrue(try XCTUnwrap(topic).hasPrefix("swag-project-change-"))
        XCTAssertEqual(Set(records.map(\.branch)).count, 1)
        XCTAssertEqual(records.last?.pullRequest, "https://github.com/fixture/repo/pull/1")
        XCTAssertEqual(try git(["show", "HEAD:value.txt"]), "before")
    }

    func testPushFailureKeepsLocalCommitForRetry() throws {
        let runner = Runner(agent: .testAgent)
        let configuration = config(.git, action: .push, branch: "develop")
        let first = try runner.run(at: checkout, configuration: configuration, harness: edit(), dataDirectory: data)
        XCTAssertEqual(first.outcome, "committed")
        XCTAssertTrue(first.terminal)
        XCTAssertNotNil(first.commit)
        _ = try remote()
        let retried = try runner.run(at: checkout, configuration: configuration, harness: edit(), dataDirectory: data)
        XCTAssertEqual(retried.outcome, "pushed", retried.detail ?? "")
        XCTAssertEqual(retried.commit, first.commit)
    }

    func testPRFailureKeepsPushedCommitAndCanRetryWithoutNewChange() throws {
        _ = try remote()
        let runner = Runner(agent: .testAgent)
        var fail = true
        runner.pullRequests.command = { args, _, _ in
            if args == ["auth", "status"] { return self.success() }
            if args.prefix(2) == ["pr", "list"] { return CommandResult(status: 0, output: "[]", timedOut: false) }
            return CommandResult(
                status: fail ? 1 : 0, output: fail ? "Temporary PR failure" : "https://github.com/fixture/repo/pull/1",
                timedOut: false)
        }
        let configuration = config(.git, action: .pr, branch: "topic")
        let first = try runner.run(at: checkout, configuration: configuration, harness: edit(), dataDirectory: data)
        XCTAssertEqual(first.outcome, "pushed")
        XCTAssertTrue(first.terminal)
        XCTAssertNil(first.pullRequest)
        fail = false
        let retried = try runner.run(at: checkout, configuration: configuration, harness: edit(), dataDirectory: data)
        XCTAssertEqual(retried.outcome, "pr_opened", retried.detail ?? "")
        XCTAssertEqual(retried.commit, first.commit)
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "2")
    }

    func testPRRetryHandlesLargeExistingDiff() throws {
        _ = try remote()
        try git(["checkout", "-b", "topic"])
        try write("large.txt", String(repeating: "existing change\n", count: 100_000))
        try git(["add", "large.txt"])
        try git(["commit", "-m", "Existing large change"])
        let commit = try git(["rev-parse", "HEAD"])
        try git(["checkout", "main"])
        let runner = Runner(agent: .testAgent)
        runner.pullRequests.command = { args, _, _ in
            CommandResult(
                status: 0, output: args.prefix(2) == ["pr", "list"] ? "[]" : "https://github.com/fixture/repo/pull/1",
                timedOut: false)
        }
        let record = try runner.run(
            at: checkout, configuration: config(.git, action: .pr, branch: "topic"),
            harness: FakeHarness { _ in self.success() }, dataDirectory: data)
        XCTAssertEqual(record.outcome, "pr_opened", record.detail ?? "")
        XCTAssertEqual(record.commit, commit)
        XCTAssertTrue(record.paths.isEmpty)
    }

    func testPRRequiresAuthenticationBeforeRunningHarness() throws {
        let runner = Runner(agent: .testAgent)
        runner.pullRequests.command = { _, _, _ in CommandResult(status: 1, output: "Not authenticated", timedOut: false) }
        XCTAssertThrowsError(
            try runner.run(
                at: checkout, configuration: config(.git, action: .pr),
                harness: FakeHarness { _ in
                    XCTFail("An unauthenticated PR must not run the harness")
                    return self.success()
                }, dataDirectory: data))
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "1")
    }

    func testPRHeadCannotEqualBase() throws {
        XCTAssertThrowsError(
            try Runner(agent: .testAgent).run(
                at: checkout, configuration: config(.git, action: .pr, branch: "main"), harness: edit(), dataDirectory: data))
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "1")
    }

    func testGeneratedPRBranchDoesNotCollideWithApplicationBranch() throws {
        _ = try remote()
        try git(["branch", "example-agent"])
        let agent = AgentDefinition(
            name: "Scout", executableName: "example-agent", mission: "Improve fixture", delivery: .git,
            gitBranch: "example-agent")
        let runner = Runner(agent: agent)
        runner.pullRequests.command = { args, _, _ in
            CommandResult(
                status: 0, output: args.prefix(2) == ["pr", "list"] ? "[]" : "https://github.com/fixture/repo/pull/1",
                timedOut: false)
        }
        var configuration = Configuration(agent: agent)
        configuration.delivery = .git
        configuration.git.action = .pr
        configuration.verification = ["test -s value.txt"]
        let record = try runner.run(at: checkout, configuration: configuration, harness: edit(), dataDirectory: data)
        XCTAssertEqual(record.outcome, "pr_opened", record.detail ?? "")
        XCTAssertTrue(record.branch.hasPrefix("example-agent-change-"))
        XCTAssertEqual(try git(["show", "example-agent:value.txt"]), "before")
    }

    func testRemoteDeliveryStillStopsAfterConsecutiveEmptyAttempts() throws {
        _ = try remote()
        var configuration = config(.git, action: .push, branch: "topic")
        configuration.limits.maxIterations = 10
        let records = try Runner(agent: .testAgent).execute(
            RunRequest(directory: checkout, configuration: configuration, dataDirectory: data), harnesses: [edit()]
        ).records
        XCTAssertEqual(records.count, 3)
        XCTAssertEqual(records.map(\.outcome), ["pushed", "pushed", "pushed"])
        XCTAssertEqual(records.map { $0.paths.isEmpty }, [false, true, true])
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "2")
    }
}
