import XCTest
@testable import SwiftAgentKit

final class PatchGuardTests: RepositoryTestCase {
    func testConfiguredProtectedGlobBlocksPublication() async throws {
        try write("swag.json", #"{"verification":["true"],"workspace":{"protectedPaths":["*.txt"]}}"#)
        let record = try await run { cwd in
            try self.write("value.txt", "changed", at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .rejected)
        XCTAssertTrue(record.detail?.contains("Configured protected path") == true)
        try assertNoCommit()
    }

    func testNewSymlinkIsRejected() async throws {
        let record = try await run { cwd in
            try FileManager.default.createSymbolicLink(
                atPath: cwd.appendingPathComponent("link").path, withDestinationPath: "/etc/passwd")
            return self.success()
        }
        XCTAssertEqual(record.outcome, .rejected)
        try assertNoCommit()
    }

    func testProtectedRenameIsRejected() async throws {
        try write("swag.json", #"{"workspace":{"protectedPaths":[".env"]}}"#)
        try write(".env", "fixture-not-a-secret")
        try git(["add", ".env"])
        try git(["commit", "-m", "Add protected fixture"])
        let record = try await run { cwd in
            try self.git(["mv", ".env", "renamed.txt"], at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .rejected)
    }

    func testTrackedBuildChangesRespectConfiguredProtection() async throws {
        // A developer's global .build ignore must not decide the expected policy.
        try git(["config", "core.excludesFile", "/dev/null"])
        try FileManager.default.createDirectory(
            at: checkout.appendingPathComponent(".build"), withIntermediateDirectories: true)
        try write(".build/tracked.txt", "original\n")
        try git(["add", "-f", ".build/tracked.txt"])
        try git(["commit", "-m", "Track a build fixture"])
        for protected in [true, false] {
            var config = try Configuration.load(workspace: Workspace(at: checkout), agent: .testAgent)
            config.workspace.protectedPaths = protected ? [".build/*"] : []
            let record = try await Runner(agent: .testAgent).run(
                at: checkout, configuration: config,
                harness: FakeHarness { cwd in
                    try self.write(".build/tracked.txt", "changed\n", at: cwd)
                    try self.write("value.txt", "after\n", at: cwd)
                    return self.success()
                }, dataDirectory: data)
            XCTAssertEqual(record.outcome, protected ? .rejected : .committed, record.detail ?? "")
            if protected {
                XCTAssertTrue(record.detail?.contains("Configured protected path: .build/tracked.txt") == true)
                XCTAssertTrue(try git(["branch", "--list", record.branch]).isEmpty)
            } else {
                XCTAssertEqual(try git(["show", "\(record.branch):.build/tracked.txt"]), "changed")
            }
        }
    }

    func testExpandedSecretAndVerificationRemovalAndConfigurablePatchLimit() async throws {
        var config = Configuration(agent: .testAgent)
        config.verification = []
        try git(["config", "core.excludesFile", "/dev/null"])
        let secretRecord = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("token.txt", "sk-ant-api03-fixture\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(secretRecord.outcome, .rejected)

        try write("Suite.swift", "@Test func passes() {}\n")
        try git(["add", "Suite.swift"])
        try git(["commit", "-m", "Add Swift Testing fixture"])
        let removedTest = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("Suite.swift", "// removed\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(removedTest.outcome, .rejected)
        XCTAssertTrue(removedTest.detail?.contains("Removal of verification") == true)

        config.limits.maxPatchBytes = 200_000
        let largeContent = String(repeating: "a", count: 120_000) + "\n"
        let largeCommit = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("large.txt", largeContent, at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(largeCommit.outcome, .committed, largeCommit.detail ?? "")
    }

    func testSecretScanAllowsSecretRemovalBlocksDotEnvAndVerificationGuardAllowsRefactors() async throws {
        var config = Configuration(agent: .testAgent)
        config.verification = []
        try git(["config", "core.excludesFile", "/dev/null"])

        // Commit a secret and a test file so we can verify deleting the secret and refactoring the test.
        try write("leaked.txt", "sk-proj-old-secret-token\n")
        try write("Suite.swift", "@Test func oldName() { #expect(true) }\n")
        try git(["add", "leaked.txt", "Suite.swift"])
        try git(["commit", "-m", "Seed secret and test fixtures"])

        let cleanupRecord = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("leaked.txt", "redacted\n", at: cwd)
                try self.write("Suite.swift", "@Test func renamed() {\n    #expect(true)\n    #expect(1 == 1)\n}\n", at: cwd)
                try self.write(".env.example", "API_KEY=\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(cleanupRecord.outcome, .committed, cleanupRecord.detail ?? "")

        let envBlocked = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write(".env.local", "TOKEN=plain\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(envBlocked.outcome, .rejected)
        XCTAssertTrue(envBlocked.detail?.contains("Environment secret file") == true)

        let relaxed = {
            var updated = config
            updated.limits.strictVerificationGuard = false
            return updated
        }()
        let relaxedRemoval = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: relaxed,
            harness: FakeHarness { cwd in
                try self.write("Suite.swift", "// intentionally retired\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(relaxedRemoval.outcome, .committed, relaxedRemoval.detail ?? "")
    }

    func testLargePatchAboveOneMiBRespectsConfiguredMaxPatchBytes() async throws {
        var config = Configuration(agent: .testAgent)
        config.verification = []
        config.limits.maxPatchBytes = 2_000_000
        let largeContent = String(repeating: "0123456789abcdef\n", count: 75_000)  // ~1.27 MiB (> 1 MiB CommandRunner cap)
        let allowed = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("large.txt", largeContent, at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(allowed.outcome, .committed, allowed.detail ?? "")

        var tighter = config
        tighter.limits.maxPatchBytes = 500_000
        let rejected = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: tighter,
            harness: FakeHarness { cwd in
                try self.write("large2.txt", largeContent, at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(rejected.outcome, .rejected)
        XCTAssertTrue(rejected.detail?.contains("Diff exceeds safety limits") == true)
    }

    func testPatchWideVerificationGuardAllowsCrossFileTestMovesAndSecretAllowlistWorks() async throws {
        var config = Configuration(agent: .testAgent)
        config.verification = []
        try write("OldTests.swift", "func testOld() { XCTAssertEqual(1, 1) }\n")
        try git(["add", "OldTests.swift"])
        try git(["commit", "-m", "Add OldTests"])

        // Moving a test from OldTests.swift to NewTests.swift has zero net assertion removal across the patch.
        let moved = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try FileManager.default.removeItem(at: cwd.appendingPathComponent("OldTests.swift"))
                try self.write("NewTests.swift", "func testMoved() { XCTAssertEqual(1, 1) }\n", at: cwd)
                // Prose mentioning short prefixes without token payload does not false-positive.
                try self.write("Docs.md", "Never commit AKIA or AIza keys.\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(moved.outcome, .committed, moved.detail ?? "")

        // Structured secret token is blocked unless matched by secretAllowlist.
        let awsKey = "AKIA" + "0123456789ABCDEF"
        let blocked = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try FileManager.default.createDirectory(
                    at: cwd.appendingPathComponent("Fixtures"), withIntermediateDirectories: true)
                try self.write("Fixtures/sample.txt", "key=\(awsKey)\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(blocked.outcome, .rejected)

        var allowlisted = config
        allowlisted.workspace.secretAllowlist = ["Fixtures/*"]
        let allowed = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: allowlisted,
            harness: FakeHarness { cwd in
                try FileManager.default.createDirectory(
                    at: cwd.appendingPathComponent("Fixtures"), withIntermediateDirectories: true)
                try self.write("Fixtures/sample.txt", "key=\(awsKey)\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(allowed.outcome, .committed, allowed.detail ?? "")
    }

    func testVerificationGuardIgnoresProseCommentsAndIOScansTextSecrets() async throws {
        var config = Configuration(agent: .testAgent)
        config.verification = []
        try write("README.md", "We assert that every test(case) passes.\n")
        try write("Logic.swift", "// We assert invariants here.\nfunc contest(_ x: Int) -> Int { x }\n")
        try git(["add", "README.md", "Logic.swift"])
        try git(["commit", "-m", "Add prose and comment fixtures"])

        // Editing prose, comments, and unrelated identifiers like `contest(` must not trigger verification guard.
        let proseEdit = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("README.md", "Updated documentation.\n", at: cwd)
                try self.write("Logic.swift", "// Updated comment.\nfunc compute(_ x: Int) -> Int { x }\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(proseEdit.outcome, .committed, proseEdit.detail ?? "")

        // IO mode still allows binary output while blocking secrets and .env files in text output.
        var ioConfig = Configuration(agent: .testAgent)
        ioConfig.verification = []
        ioConfig.workspace.mode = .io
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent("input"), withIntermediateDirectories: true)
        try write("input/source.txt", "data\n")
        let ioSecret = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: ioConfig,
            harness: FakeHarness { cwd in
                try self.write("output/report.md", "token=ghp_1234567890abcdef123456\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(ioSecret.outcome, .rejected)
        XCTAssertTrue(ioSecret.detail?.contains("possible secrets") == true, ioSecret.detail ?? "")

        let ioEnv = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: ioConfig,
            harness: FakeHarness { cwd in
                try self.write("output/.env.prod", "SECRET=1\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(ioEnv.outcome, .rejected)
        XCTAssertTrue(ioEnv.detail?.contains("Environment secret file") == true, ioEnv.detail ?? "")

        let ioBinary = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: ioConfig,
            harness: FakeHarness { cwd in
                try Data([0x00, 0x01, 0x02, 0xFF]).write(to: cwd.appendingPathComponent("output/artifact.bin"))
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(ioBinary.outcome, .committed, ioBinary.detail ?? "")
    }
}
