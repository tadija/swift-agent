import XCTest
@testable import SwiftAgentKit

final class BranchOwnershipTests: RepositoryTestCase {
    func testSecondRunContinuesOnSwiftAgentBranch() async throws {
        let first = try await run { cwd in
            try self.write("value.txt", "first\n", at: cwd)
            return self.success()
        }
        let second = try await run { cwd in
            XCTAssertEqual(try String(contentsOf: cwd.appendingPathComponent("value.txt"), encoding: .utf8), "first\n")
            try self.write("value.txt", "second\n", at: cwd)
            return self.success()
        }
        XCTAssertEqual(second.outcome, .committed, second.detail ?? "")
        XCTAssertEqual(second.baseline, first.commit)
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "3")
    }

    func testDivergenceRefusesToRewriteBranch() async throws {
        let first = try await run { cwd in
            try self.write("value.txt", "first\n", at: cwd)
            return self.success()
        }
        try write("other.txt", "development\n")
        try git(["add", "."])
        try git(["commit", "-m", "Development diverges"])
        await assertThrowsAsync {
            try await run { _ in
                XCTFail("Must not invoke harness")
                return self.success()
            }
        }
        XCTAssertEqual(try git(["rev-parse", first.branch]), first.commit)
    }

    func testRepositoryLockSpansDifferentStateRoots() async throws {
        let repo = try Workspace(at: checkout)
        let lock = try RepositoryLock(at: repo.commonDirectory.appendingPathComponent("swag.lock"))
        defer { lock.release() }
        await assertThrowsAsync { try await run { _ in self.success() } }
    }

    func testInterruptedRecordIsReconciledBeforeRestart() async throws {
        let repo = try Workspace(at: checkout)
        let store = try StateStore(repository: repo, dataDirectory: data)
        try store.save(
            Record(
                id: "interrupted-test", sessionID: "interrupted-session", harness: "fixture", repository: checkout.path,
                branch: "swag/project", started: Date(), outcome: .running))
        let record = try await run { _ in self.success() }
        XCTAssertEqual(record.outcome, .noCandidate)
        let recovered = try JSONDecoder().decode(
            Record.self, from: Data(contentsOf: store.directory.appendingPathComponent("interrupted-test.json")))
        XCTAssertEqual(recovered.outcome, .interrupted)
    }

    func testExistingUnownedBranchIsNeverAdopted() async throws {
        try git(["branch", "swag/project"])
        await assertThrowsAsync {
            try await run { _ in
                XCTFail("Must not invoke harness")
                return self.success()
            }
        }
        XCTAssertEqual(try git(["rev-parse", "swag/project"]), try git(["rev-parse", "HEAD"]))
    }

    func testForceAdoptsDivergedBranchAndPreservesItsHistory() async throws {
        try git(["checkout", "-b", "existing"])
        try write("value.txt", "existing work\n")
        try git(["commit", "-am", "Existing branch work"])
        let tip = try git(["rev-parse", "HEAD"])
        try git(["checkout", "main"])
        try write("main.txt", "development work\n")
        try git(["add", "."])
        try git(["commit", "-m", "Diverge from target"])
        let head = try git(["rev-parse", "HEAD"])
        var config = try Configuration.load(workspace: Workspace(at: checkout), agent: .testAgent)
        config.git.branch = "existing"
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                XCTAssertEqual(
                    try String(contentsOf: cwd.appendingPathComponent("value.txt"), encoding: .utf8), "existing work\n")
                try self.write("value.txt", "improved\n", at: cwd)
                return self.success()
            }, dataDirectory: data, force: true)
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertEqual(record.baseline, tip)
        XCTAssertEqual(try git(["rev-parse", "existing^"]), tip)
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try git(["status", "--porcelain"]), "")
    }

    func testForceAdoptsExternallyChangedBranchWithoutChanges() async throws {
        let first = try await run { cwd in
            try self.write("value.txt", "first\n", at: cwd)
            return self.success()
        }
        try git(["update-ref", "refs/heads/" + first.branch, "HEAD"])
        await assertThrowsAsync {
            try await run { _ in
                XCTFail("Must require explicit adoption")
                return self.success()
            }
        }
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, harness: FakeHarness { _ in self.success() }, dataDirectory: data, force: true)
        XCTAssertEqual(record.outcome, .noCandidate)
        let followUpOutcome = try await run { _ in self.success() }.outcome
        XCTAssertEqual(followUpOutcome, .noCandidate)
    }

    func testExplicitBranchAllowsCheckedOutTargetsIncludingLinkedWorktrees() async throws {
        var config = Configuration(agent: .testAgent)
        config.verification = ["test -s value.txt"]
        config.git.branch = "main"
        let harness = FakeHarness { cwd in
            try self.write("value.txt", "after\n", at: cwd)
            return self.success()
        }
        let first = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config, harness: harness, dataDirectory: data)
        XCTAssertEqual(first.outcome, .committed, first.detail ?? "")
        XCTAssertEqual(try git(["status", "--porcelain"]), "")
        let linked = temporary.appendingPathComponent("linked-force")
        try git(["worktree", "add", "-b", "existing", linked.path])
        config.git.branch = "existing"
        let second = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "linked\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(second.outcome, .committed, second.detail ?? "")
        XCTAssertEqual(try git(["status", "--porcelain"], at: linked), "")
        XCTAssertEqual(try git(["show", "HEAD:value.txt"], at: linked), "linked")
        XCTAssertEqual(try git(["show", "HEAD:value.txt"]), "after")
    }

    func testForceDoesNotOverwriteConcurrentBranchChanges() async throws {
        try git(["branch", "existing"])
        let original = try git(["rev-parse", "HEAD"])
        var config = try Configuration.load(workspace: Workspace(at: checkout), agent: .testAgent)
        config.git.branch = "existing"
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "improvement\n", at: cwd)
                // Simulate another process deleting the target while the harness runs.
                try self.git(["update-ref", "-d", "refs/heads/existing"])
                return self.success()
            }, dataDirectory: data, force: true)
        XCTAssertNotEqual(record.outcome, .committed)
        XCTAssertEqual(try git(["branch", "--list", "existing"]), "")
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), original)
    }

    func testLinkedWorktreeUsesSameRepositoryIdentityAndLock() async throws {
        let linked = temporary.appendingPathComponent("linked")
        try git(["worktree", "add", "--detach", linked.path])
        defer { _ = try? git(["worktree", "remove", "--force", linked.path]) }
        let main = try Workspace(at: checkout)
        let other = try Workspace(at: linked)
        XCTAssertEqual(main.commonDirectory, other.commonDirectory)
        let lock = try RepositoryLock(at: main.commonDirectory.appendingPathComponent("swag.lock"))
        defer { lock.release() }
        await assertThrowsAsync {
            try await Runner(agent: .testAgent).run(
                at: linked, harness: FakeHarness { _ in self.success() }, dataDirectory: data)
        }
    }

    func testDetachedDevelopmentCheckoutIsSupported() async throws {
        try git(["checkout", "--detach"])
        let record = try await run { cwd in
            try self.write("value.txt", "after\n", at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertEqual(try git(["rev-parse", "--abbrev-ref", "HEAD"]), "HEAD")
    }

    func testEmptyRepositoryIsRejected() async throws {
        let empty = temporary.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try git(["init"], at: empty)
        XCTAssertThrowsError(try Workspace(at: empty))
    }

    func testCorruptHistoryBlocksUnsafeRestart() async throws {
        let store = try StateStore(repository: Workspace(at: checkout), dataDirectory: data)
        try Data("invalid JSON".utf8).write(to: store.directory.appendingPathComponent("latest.json"))
        await assertThrowsAsync {
            try await run { _ in
                XCTFail("Must not resume with corrupt history")
                return self.success()
            }
        }
    }

    func testRefusesDataDirectoryInsideCheckoutBeforeWritingState() async throws {
        let inside = checkout.appendingPathComponent("state")
        let alias = temporary.appendingPathComponent("checkout-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: checkout)
        for location in [inside, alias.appendingPathComponent("state")] {
            await assertThrowsAsync {
                try await Runner(agent: .testAgent).run(
                    at: checkout,
                    harness: FakeHarness { _ in
                        XCTFail("Harness should not run")
                        return self.success()
                    }, dataDirectory: location)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: inside.path))
        XCTAssertTrue(try git(["status", "--porcelain"]).isEmpty)
    }
}
