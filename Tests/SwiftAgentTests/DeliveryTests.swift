import Synchronization
import XCTest
@testable import SwiftAgentKit

final class DeliveryTests: RepositoryTestCase {
    private func config(_ delivery: Delivery, action: GitAction = .commit, branch: String? = nil) -> Configuration {
        var configuration = Configuration(agent: .testAgent)
        configuration.workspace.delivery = delivery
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

    func testGenericAndApplicationDefaults() async throws {
        XCTAssertEqual(Configuration().workspace.delivery, .local)
        XCTAssertNil(Configuration().git.branch)
        let agent = AgentDefinition(
            name: "Example Agent", executableName: "example-agent", mission: "Improve the fixture", delivery: .git,
            gitBranch: "example-agent")
        XCTAssertEqual(Configuration(agent: agent).workspace.delivery, .git)
        XCTAssertEqual(Configuration(agent: agent).git.action, .commit)
        var configuration = Configuration(agent: agent)
        configuration.verification = ["test -s value.txt"]
        let record = try await Runner(agent: agent).run(
            at: checkout, configuration: configuration, harness: edit(), dataDirectory: data)
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertEqual(record.branch, "example-agent")
        XCTAssertEqual(try git(["show", "HEAD:value.txt"]), "before")
    }

    func testLocalPreservesIndexAndSeesExistingEditsWithoutCreatingCommits() async throws {
        try write("value.txt", "staged\n")
        try git(["add", "value.txt"])
        try write("value.txt", "unstaged\n")
        try write("personal.txt", "personal\n")
        let index = try Data(contentsOf: checkout.appendingPathComponent(".git/index"))
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config(.local),
            harness: FakeHarness { cwd in
                XCTAssertEqual(try String(contentsOf: cwd.appendingPathComponent("value.txt"), encoding: .utf8), "unstaged\n")
                XCTAssertEqual(
                    try String(contentsOf: cwd.appendingPathComponent("personal.txt"), encoding: .utf8), "personal\n")
                try self.write("value.txt", "unstaged\nagent addition\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .changed, record.detail ?? "")
        XCTAssertNil(record.commit)
        XCTAssertEqual(record.branch, "main")
        XCTAssertEqual(try Data(contentsOf: checkout.appendingPathComponent(".git/index")), index)
        XCTAssertEqual(
            try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "unstaged\nagent addition\n")
        XCTAssertEqual(try git(["show", ":value.txt"]), "staged")
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "1")
    }

    func testLocalIterationsContinueFromPreviousFileChanges() async throws {
        var configuration = config(.local)
        configuration.limits.maxIterations = 3
        let records = try await Runner(agent: .testAgent).execute(
            RunRequest(directory: checkout, configuration: configuration, dataDirectory: data), harnesses: [edit()]
        ).records
        XCTAssertEqual(records.map(\.outcome), [.changed, .noCandidate, .noCandidate])
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "1")
    }

    func testLocalOtherBranchLeavesChangesInRetainedWorktree() async throws {
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config(.local, branch: "develop"), harness: edit(), dataDirectory: data)
        XCTAssertEqual(record.outcome, .changed, record.detail ?? "")
        let directory = URL(fileURLWithPath: try XCTUnwrap(record.checkout))
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("value.txt"), encoding: .utf8), "after\n")
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "before\n")
        XCTAssertEqual(try git(["symbolic-ref", "--short", "HEAD"], at: directory), "develop")
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "1")
    }

    func testLocalRejectsConcurrentDestinationEdits() async throws {
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config(.local),
            harness: FakeHarness { cwd in
                try self.write("value.txt", "agent\n", at: cwd)
                try self.write("value.txt", "concurrent\n")
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .rejected)
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "concurrent\n")
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "1")
    }

    func testCommitCurrentBranchPreservesUnrelatedStagedAndUnstagedEdits() async throws {
        try write("other.txt", "original\n")
        try git(["add", "other.txt"])
        try git(["commit", "-m", "Other file"])
        try write("other.txt", "staged\n")
        try git(["add", "other.txt"])
        try write("other.txt", "unstaged\n")
        let staged = try git(["diff", "--cached"])
        let unstaged = try git(["diff"])
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config(.git, action: .commit, branch: "main"), harness: edit(), dataDirectory: data)
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), record.commit)
        XCTAssertEqual(try git(["diff", "--cached"]), staged)
        XCTAssertEqual(try git(["diff"]), unstaged)
        XCTAssertEqual(try git(["show", "HEAD:other.txt"]), "original")
        XCTAssertEqual(try git(["show", "HEAD:value.txt"]), "after")
    }

    func testCommitRefusesOverlappingUserEdits() async throws {
        try write("value.txt", "user work\n")
        let head = try git(["rev-parse", "HEAD"])
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config(.git, action: .commit, branch: "main"), harness: edit(), dataDirectory: data)
        XCTAssertEqual(record.outcome, .rejected, record.detail ?? "")
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "user work\n")
    }

    func testExplicitExistingBranchNeedsNoForce() async throws {
        try git(["branch", "develop"])
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config(.git, action: .commit, branch: "develop"), harness: edit(), dataDirectory: data)
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertEqual(record.branch, "develop")
        XCTAssertEqual(try git(["show", "develop:value.txt"]), "after")
        XCTAssertEqual(try git(["show", "HEAD:value.txt"]), "before")
    }

    func testPushModeUsesNormalPushAndNeverCallsGitHub() async throws {
        let remote = try remote()
        let runner = Runner(agent: .testAgent)
        runner.pullRequests.command = { _, _, _ in
            XCTFail("Push delivery must not invoke gh")
            return CommandResult(status: 0, output: "ok", timedOut: false)
        }
        let record = try await runner.run(
            at: checkout, configuration: config(.git, action: .push, branch: "main"), harness: edit(), dataDirectory: data)
        XCTAssertEqual(record.outcome, .pushed, record.detail ?? "")
        XCTAssertEqual(try git(["--git-dir=" + remote.path, "rev-parse", "main"]), record.commit)
    }

    func testPRGeneratesTopicBranchAndReusesExistingPullRequest() async throws {
        _ = try remote()
        let runner = Runner(agent: .testAgent)
        let state = Mutex((created: 0, topic: nil as String?))
        runner.pullRequests.command = { args, _, _ in
            if args == ["auth", "status"] { return CommandResult(status: 0, output: "ok", timedOut: false) }
            XCTAssertTrue(args.contains("--base"))
            XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--base")) + 1], "main")
            let head = args[try XCTUnwrap(args.firstIndex(of: "--head")) + 1]
            let alreadyCreated = state.withLock { value -> Int in
                value.topic = head
                return value.created
            }
            if args.prefix(2) == ["pr", "list"] {
                return CommandResult(
                    status: 0, output: alreadyCreated == 0 ? "[]" : "[{\"url\":\"https://github.com/fixture/repo/pull/1\"}]",
                    timedOut: false)
            }
            XCTAssertEqual(Array(args.prefix(2)), ["pr", "create"])
            let body = URL(fileURLWithPath: args[try XCTUnwrap(args.firstIndex(of: "--body-file")) + 1])
            XCTAssertTrue(try String(contentsOf: body, encoding: .utf8).contains("Verification: 1 checks passed."))
            state.withLock { $0.created += 1 }
            return CommandResult(status: 0, output: "https://github.com/fixture/repo/pull/1\n", timedOut: false)
        }
        var configuration = config(.git, action: .pr)
        configuration.limits.maxIterations = 2
        var iteration = 0
        let records = try await runner.execute(
            RunRequest(directory: checkout, configuration: configuration, dataDirectory: data),
            harnesses: [
                FakeHarness { cwd in
                    iteration += 1
                    try self.write("value.txt", "iteration \(iteration)\n", at: cwd)
                    return self.success()
                }
            ]
        ).records
        let observed = state.withLock { $0 }
        XCTAssertEqual(records.map(\.outcome), [.prOpened, .prOpened])
        XCTAssertEqual(observed.created, 1)
        XCTAssertTrue(try XCTUnwrap(observed.topic).hasPrefix("swag-project-change-"))
        XCTAssertEqual(Set(records.map(\.branch)).count, 1)
        XCTAssertEqual(records.last?.pullRequest, "https://github.com/fixture/repo/pull/1")
        XCTAssertEqual(try git(["show", "HEAD:value.txt"]), "before")
    }

    func testPushFailureKeepsLocalCommitForRetry() async throws {
        let runner = Runner(agent: .testAgent)
        let configuration = config(.git, action: .push, branch: "develop")
        let first = try await runner.run(at: checkout, configuration: configuration, harness: edit(), dataDirectory: data)
        XCTAssertEqual(first.outcome, .committed)
        XCTAssertTrue(first.terminal)
        XCTAssertNotNil(first.commit)
        _ = try remote()
        let retried = try await runner.run(at: checkout, configuration: configuration, harness: edit(), dataDirectory: data)
        XCTAssertEqual(retried.outcome, .pushed, retried.detail ?? "")
        XCTAssertEqual(retried.commit, first.commit)
    }

    func testPRFailureKeepsPushedCommitAndCanRetryWithoutNewChange() async throws {
        _ = try remote()
        let runner = Runner(agent: .testAgent)
        let shouldFail = Mutex(true)
        runner.pullRequests.command = { args, _, _ in
            if args == ["auth", "status"] { return CommandResult(status: 0, output: "ok", timedOut: false) }
            if args.prefix(2) == ["pr", "list"] { return CommandResult(status: 0, output: "[]", timedOut: false) }
            let fail = shouldFail.withLock { $0 }
            return CommandResult(
                status: fail ? 1 : 0, output: fail ? "Temporary PR failure" : "https://github.com/fixture/repo/pull/1",
                timedOut: false)
        }
        let configuration = config(.git, action: .pr, branch: "topic")
        let first = try await runner.run(at: checkout, configuration: configuration, harness: edit(), dataDirectory: data)
        XCTAssertEqual(first.outcome, .pushed)
        XCTAssertTrue(first.terminal)
        XCTAssertNil(first.pullRequest)
        shouldFail.withLock { $0 = false }
        let retried = try await runner.run(at: checkout, configuration: configuration, harness: edit(), dataDirectory: data)
        XCTAssertEqual(retried.outcome, .prOpened, retried.detail ?? "")
        XCTAssertEqual(retried.commit, first.commit)
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "2")
    }

    func testPRRetryHandlesLargeExistingDiff() async throws {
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
        let record = try await runner.run(
            at: checkout, configuration: config(.git, action: .pr, branch: "topic"),
            harness: FakeHarness { _ in self.success() }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .prOpened, record.detail ?? "")
        XCTAssertEqual(record.commit, commit)
        XCTAssertTrue(record.paths.isEmpty)
    }

    func testPRRequiresAuthenticationBeforeRunningHarness() async throws {
        let runner = Runner(agent: .testAgent)
        runner.pullRequests.command = { _, _, _ in CommandResult(status: 1, output: "Not authenticated", timedOut: false) }
        await assertThrowsAsync {
            try await runner.run(
                at: checkout, configuration: config(.git, action: .pr),
                harness: FakeHarness { _ in
                    XCTFail("An unauthenticated PR must not run the harness")
                    return self.success()
                }, dataDirectory: data)
        }
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "1")
    }

    func testPRHeadCannotEqualBase() async throws {
        await assertThrowsAsync {
            try await Runner(agent: .testAgent).run(
                at: checkout, configuration: config(.git, action: .pr, branch: "main"), harness: edit(), dataDirectory: data)
        }
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "1")
    }

    func testGeneratedPRBranchDoesNotCollideWithApplicationBranch() async throws {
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
        configuration.workspace.delivery = .git
        configuration.git.action = .pr
        configuration.verification = ["test -s value.txt"]
        let record = try await runner.run(at: checkout, configuration: configuration, harness: edit(), dataDirectory: data)
        XCTAssertEqual(record.outcome, .prOpened, record.detail ?? "")
        XCTAssertTrue(record.branch.hasPrefix("example-agent-change-"))
        XCTAssertEqual(try git(["show", "example-agent:value.txt"]), "before")
    }

    func testRemoteDeliveryStillStopsAfterConsecutiveEmptyAttempts() async throws {
        _ = try remote()
        var configuration = config(.git, action: .push, branch: "topic")
        configuration.limits.maxIterations = 10
        let records = try await Runner(agent: .testAgent).execute(
            RunRequest(directory: checkout, configuration: configuration, dataDirectory: data), harnesses: [edit()]
        ).records
        XCTAssertEqual(records.count, 3)
        XCTAssertEqual(records.map(\.outcome), [.pushed, .pushed, .pushed])
        XCTAssertEqual(records.map { $0.paths.isEmpty }, [false, true, true])
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "2")
    }

    func testGitLabForgeCreatesAndReusesMergeRequestAndCustomProviderWorks() async throws {
        _ = try remote()
        let runner = Runner(agent: .testAgent)
        let state = Mutex((calls: [[String]](), created: 0))
        runner.pullRequests.command = { args, _, _ in
            let alreadyCreated = state.withLock { value -> Int in
                value.calls.append(args)
                return value.created
            }
            if args == ["auth", "status"] { return CommandResult(status: 0, output: "ok", timedOut: false) }
            if args.prefix(2) == ["mr", "list"] {
                return CommandResult(
                    status: 0,
                    output: alreadyCreated > 0
                        ? #"[{"web_url":"https://gitlab.example.com/group/repo/-/merge_requests/7"}]"# : "[]", timedOut: false)
            }
            XCTAssertEqual(Array(args.prefix(2)), ["mr", "create"])
            state.withLock { $0.created += 1 }
            return CommandResult(
                status: 0, output: "Created MR:\nhttps://gitlab.example.com/group/repo/-/merge_requests/7\n", timedOut: false)
        }
        var configuration = config(.git, action: .pr, branch: "gitlab-topic")
        configuration.git.forge = .gitlab
        configuration.limits.maxIterations = 2
        var iter = 0
        let records = try await runner.execute(
            RunRequest(directory: checkout, configuration: configuration, dataDirectory: data),
            harnesses: [
                FakeHarness { cwd in
                    iter += 1
                    try self.write("value.txt", "gl-\(iter)\n", at: cwd)
                    return self.success()
                }
            ]
        ).records
        let observed = state.withLock { $0 }
        XCTAssertEqual(records.map(\.outcome), [.prOpened, .prOpened])
        XCTAssertEqual(observed.created, 1)
        XCTAssertEqual(records.last?.pullRequest, "https://gitlab.example.com/group/repo/-/merge_requests/7")
        XCTAssertTrue(observed.calls.contains { $0.prefix(2) == ["mr", "create"] })

        // Verify auto forge resolution detects GitLab remotes.
        try git(["remote", "set-url", "origin", "https://gitlab.com/example/project.git"])
        let workspace = try await Workspace.open(at: checkout)
        let resolvedGitLab = await PullRequests.resolveForgeAsync(.auto, repository: workspace)
        XCTAssertEqual(resolvedGitLab, .gitlab)
        try git(["remote", "set-url", "origin", "https://github.com/example/project.git"])
        let resolvedGitHub = await PullRequests.resolveForgeAsync(.auto, repository: workspace)
        XCTAssertEqual(resolvedGitHub, .github)

        // Verify custom PullRequestProvider injection works end-to-end.
        struct StubProvider: PullRequestProvider {
            func check(repository: Workspace, timeout: TimeInterval) throws {}
            func publish(
                repository: Workspace, branch: String, base: String, title: String, bodyFile: URL, timeout: TimeInterval
            ) throws -> String { "https://forge.example.com/pr/99" }
        }
        let customRunner = Runner(agent: .testAgent)
        customRunner.pullRequestProvider = StubProvider()
        let bare = temporary.appendingPathComponent("custom-remote.git")
        try git(["init", "--bare", bare.path])
        try git(["remote", "set-url", "origin", bare.path])
        let customConfig = config(.git, action: .pr, branch: "custom-forge-topic")
        let customRecord = try await customRunner.run(
            at: checkout, configuration: customConfig, harness: edit("custom\n"), dataDirectory: data)
        XCTAssertEqual(customRecord.outcome, .prOpened, customRecord.detail ?? "")
        XCTAssertEqual(customRecord.pullRequest, "https://forge.example.com/pr/99")
    }

    func testLocalDeliverySnapshotsCleanlyWhenDotBuildIsIgnoredAndPresent() async throws {
        try write(".gitignore", ".build\n")
        try git(["add", ".gitignore"])
        try git(["commit", "-m", "Ignore .build"])
        try FileManager.default.createDirectory(
            at: checkout.appendingPathComponent(".build/debug"), withIntermediateDirectories: true)
        try write(".build/debug/artifact", "compiled\n")
        try write("untracked-note.txt", "keep me\n")

        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config(.local), harness: edit("updated-with-build\n"), dataDirectory: data)
        XCTAssertEqual(record.outcome, .changed, record.detail ?? "")
        XCTAssertEqual(
            try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "updated-with-build\n")
        XCTAssertEqual(
            try String(contentsOf: checkout.appendingPathComponent(".build/debug/artifact"), encoding: .utf8), "compiled\n")
        XCTAssertEqual(
            try String(contentsOf: checkout.appendingPathComponent("untracked-note.txt"), encoding: .utf8), "keep me\n")
    }

    func testGitIncludeHarnessControlsCommitSubjectSignature() async throws {
        var withTag = config(.git, branch: "with-harness-tag")
        XCTAssertTrue(withTag.git.includeHarness)
        let tagged = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: withTag, harness: edit("tagged\n"), dataDirectory: data)
        XCTAssertEqual(tagged.outcome, .committed, tagged.detail ?? "")
        XCTAssertEqual(try git(["log", "-1", "--format=%s", tagged.branch]), "swag: Correct the value fixture [fake]")

        withTag.git.branch = "without-harness-tag"
        withTag.git.includeHarness = false
        let untagged = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: withTag, harness: edit("untagged\n"), dataDirectory: data)
        XCTAssertEqual(untagged.outcome, .committed, untagged.detail ?? "")
        XCTAssertEqual(try git(["log", "-1", "--format=%s", untagged.branch]), "swag: Correct the value fixture")
    }
}
