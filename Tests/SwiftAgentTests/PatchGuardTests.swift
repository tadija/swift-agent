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

    func testProtectedPathsHandleLeadingDotSlashAndMacOSCaseVariants() async throws {
        let protected = ["swag.json", "*.txt", "vendor/*", ".build/*"]
        for path in ["swag.json", "./swag.json", "./vendor/lib.swift"] {
            XCTAssertThrowsError(try WorkspaceFiles.validateChange(path: path, protectedPaths: protected), path)
        }
        #if os(macOS)
            for path in ["SWAG.json", "./SWAG.json", "VALUE.TXT", "VENDOR/lib.swift", ".BUILD/tracked.txt"] {
                XCTAssertThrowsError(
                    try WorkspaceFiles.validateChange(path: path, protectedPaths: protected),
                    "Expected case-insensitive macOS protected path to fail: \(path)")
            }

            try write("swag.json", #"{"verification":[],"workspace":{"protectedPaths":["*.txt"]}}"#)
            let tools = WorkspaceTools(
                root: checkout, protectedPaths: ["swag.json", "*.txt"], deadline: ProcessInfo.processInfo.systemUptime + 10)
            await assertThrowsAsync {
                try await tools.execute("write_file", arguments: ["path": .string("SWAG.json"), "content": "{}"])
            }
            XCTAssertTrue(
                try String(contentsOf: checkout.appendingPathComponent("swag.json"), encoding: .utf8).contains("protectedPaths")
            )

            let record = try await run { cwd in
                try self.write("UPPER.TXT", "changed", at: cwd)
                return self.success()
            }
            XCTAssertEqual(record.outcome, .rejected)
            XCTAssertTrue(record.detail?.contains("Configured protected path") == true, record.detail ?? "")
            try assertNoCommit()
        #else
            XCTAssertNoThrow(try WorkspaceFiles.validateChange(path: "SWAG.json", protectedPaths: ["swag.json"]))
            XCTAssertNoThrow(try WorkspaceFiles.validateChange(path: "VALUE.TXT", protectedPaths: ["*.txt"]))
        #endif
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
        XCTAssertTrue(rejected.detail?.contains("Diff exceeds maxPatchBytes limit") == true, rejected.detail ?? "")
        XCTAssertTrue(rejected.detail?.contains("500000 bytes") == true, rejected.detail ?? "")
        XCTAssertFalse(rejected.detail?.contains("Possible secret") == true, rejected.detail ?? "")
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
        XCTAssertTrue(ioSecret.detail?.contains("Possible secret detected in output/report.md") == true, ioSecret.detail ?? "")
        XCTAssertFalse(ioSecret.detail?.contains("maxPatchBytes") == true, ioSecret.detail ?? "")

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

    func testBoundedStreamingPatchValidationHandlesLargeIOAndChunkBoundarySecrets() async throws {
        // IO mode allows text outputs larger than limits.maxPatchBytes while streaming in bounded chunks.
        var ioConfig = Configuration(agent: .testAgent)
        ioConfig.verification = []
        ioConfig.workspace.mode = .io
        ioConfig.limits.maxPatchBytes = 2_000
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent("input"), withIntermediateDirectories: true)
        try write("input/source.txt", "data\n")
        let largeCleanReport = String(repeating: "report-line-0123456789\n", count: 1_000)
        let ioLarge = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: ioConfig,
            harness: FakeHarness { cwd in
                try self.write("output/report.txt", largeCleanReport, at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(ioLarge.outcome, .committed, ioLarge.detail ?? "")

        // Direct streaming patch validation catches a secret straddling a chunk boundary in an overlong line.
        let token = "ghp_" + "1234567890abcdef123456"
        let header = "diff --git a/output/blob.txt b/output/blob.txt\n--- /dev/null\n+++ b/output/blob.txt\n"
        let overlongSecretPatch =
            header + "+" + String(repeating: "x", count: 118) + " " + token + " " + String(repeating: "y", count: 150) + "\n"
        let patchURL = temporary.appendingPathComponent("chunk-secret.diff")
        try Data(overlongSecretPatch.utf8).write(to: patchURL)
        XCTAssertThrowsError(
            try PatchGuard.validatePatchFile(
                at: patchURL, paths: ["output/blob.txt"], maxPatchBytes: 10_000, strictVerificationGuard: false,
                secretAllowlist: [], chunkSize: 128, maxLineBufferBytes: 128, overlapBytes: 64)
        ) { error in
            let description = String(describing: error)
            XCTAssertTrue(description.contains("Possible secret detected in output/blob.txt"), description)
            XCTAssertFalse(description.contains(token), description)
        }

        // Allowlist still applies when scanning streamed overlong lines.
        XCTAssertNoThrow(
            try PatchGuard.validatePatchFile(
                at: patchURL, paths: ["output/blob.txt"], maxPatchBytes: 10_000, strictVerificationGuard: false,
                secretAllowlist: ["output/*"], chunkSize: 128, maxLineBufferBytes: 128, overlapBytes: 64))

        // Hard size bound rejects oversized patch files without loading them into memory.
        XCTAssertThrowsError(
            try PatchGuard.validatePatchFile(
                at: patchURL, paths: ["output/blob.txt"], maxPatchBytes: 128, strictVerificationGuard: false,
                secretAllowlist: ["output/*"], chunkSize: 64, maxLineBufferBytes: 64, overlapBytes: 32)
        ) { error in
            let description = String(describing: error)
            XCTAssertTrue(description.contains("Diff exceeds maxPatchBytes limit"), description)
            XCTAssertTrue(description.contains("128 bytes"), description)
            XCTAssertFalse(description.contains("Possible secret"), description)
        }
    }

    func testValidatePatchTextEmitsSpecificDiagnosticsForEachGuard() {
        // 1. Patch size limit exceeded.
        let oversized = "diff --git a/big.txt b/big.txt\n--- /dev/null\n+++ b/big.txt\n+" + String(repeating: "x", count: 200)
        XCTAssertThrowsError(
            try PatchGuard.validatePatchText(
                oversized, paths: ["big.txt"], maxPatchBytes: 100, strictVerificationGuard: true, secretAllowlist: [])
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("Diff exceeds maxPatchBytes limit"), message)
            XCTAssertTrue(message.contains("> 100 bytes"), message)
            XCTAssertFalse(message.contains("Possible secret"), message)
            XCTAssertFalse(message.contains("Environment secret"), message)
        }

        // 2. Secret detection with and without file path (never echoes the secret value).
        let token = "ghp_" + "9876543210abcdef123456"
        let namedSecretPatch =
            "diff --git a/app/config.swift b/app/config.swift\n--- /dev/null\n+++ b/app/config.swift\n+let k = \"\(token)\"\n"
        XCTAssertThrowsError(
            try PatchGuard.validatePatchText(
                namedSecretPatch, paths: ["app/config.swift"], maxPatchBytes: 10_000, strictVerificationGuard: true,
                secretAllowlist: [])
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("Possible secret detected in app/config.swift"), message)
            XCTAssertFalse(message.contains("maxPatchBytes"), message)
            XCTAssertFalse(message.contains(token), message)
        }

        XCTAssertThrowsError(
            try PatchGuard.validatePatchText(
                "+token=\(token)\n", paths: [], maxPatchBytes: 10_000, strictVerificationGuard: true, secretAllowlist: [])
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("Possible secret detected in diff"), message)
            XCTAssertFalse(message.contains(token), message)
        }

        // 3. Environment secret file.
        XCTAssertThrowsError(
            try PatchGuard.validatePatchText(
                "+KEY=value\n", paths: [".env.staging"], maxPatchBytes: 10_000, strictVerificationGuard: true,
                secretAllowlist: [])
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("Environment secret file requires human review: .env.staging"), message)
            XCTAssertFalse(message.contains("maxPatchBytes"), message)
        }

        // 4. Verification removal: removed assertion vs. added skip marker vs. both.
        let removedAssertionPatch =
            "diff --git a/Tests.swift b/Tests.swift\n--- a/Tests.swift\n+++ b/Tests.swift\n-XCT" + "AssertEqual(1, 1)\n"
        XCTAssertThrowsError(
            try PatchGuard.validatePatchText(
                removedAssertionPatch, paths: ["Tests.swift"], maxPatchBytes: 10_000, strictVerificationGuard: true,
                secretAllowlist: [])
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("Removal of verification requires human review"), message)
            XCTAssertTrue(message.contains("removed 1 verification marker(s), added 0"), message)
            XCTAssertFalse(message.contains("skip marker"), message)
        }

        let addedSkipPatch =
            "diff --git a/Tests.swift b/Tests.swift\n--- a/Tests.swift\n+++ b/Tests.swift\n+throw XCT" + "Skip(\"disabled\")\n"
        XCTAssertThrowsError(
            try PatchGuard.validatePatchText(
                addedSkipPatch, paths: ["Tests.swift"], maxPatchBytes: 10_000, strictVerificationGuard: true,
                secretAllowlist: [])
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("Removal of verification requires human review"), message)
            XCTAssertTrue(message.contains("added 1 skip marker(s), removed 0"), message)
            XCTAssertFalse(message.contains("verification marker"), message)
        }

        let bothPatch =
            "diff --git a/Tests.swift b/Tests.swift\n--- a/Tests.swift\n+++ b/Tests.swift\n-XCT" + "AssertTrue(ok)\n+throw XCT"
            + "Skip(\"disabled\")\n"
        XCTAssertThrowsError(
            try PatchGuard.validatePatchText(
                bothPatch, paths: ["Tests.swift"], maxPatchBytes: 10_000, strictVerificationGuard: true, secretAllowlist: [])
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("removed 1 verification marker(s), added 0"), message)
            XCTAssertTrue(message.contains("added 1 skip marker(s), removed 0"), message)
        }
    }

    func testExtractedPatchGuardSnapshotAndCleanupUnits() async throws {
        // PatchGuard documentation path & marker counting helpers.
        XCTAssertTrue(PatchGuard.isDocumentationPath("Docs/README.md"))
        XCTAssertFalse(PatchGuard.isDocumentationPath("Sources/App.swift"))
        XCTAssertFalse(PatchGuard.isDocumentationPath(nil))
        let sampleSource =
            "// commented " + "XCT" + "AssertTrue(false)\n" + "XCT" + "AssertEqual(1, 1)\nthrow " + "XCT" + "Skip(\"later\")\n"
        let counts = PatchGuard.countVerificationMarkers(in: sampleSource)
        XCTAssertEqual(counts, PatchGuard.VerificationMarkerCounts(verification: 1, skips: 1))

        // Workspace.snapshotTreeAsync captures untracked changes without mutating the real index.
        let workspace = try await Workspace.open(at: checkout)
        let baseline = try await workspace.gitAsync(["rev-parse", "HEAD"])
        let indexURL = temporary.appendingPathComponent("snapshot-test-index")
        let cleanTree = try await workspace.snapshotTreeAsync(at: checkout, baseline: baseline, index: indexURL)
        try write("untracked-snapshot.txt", "hello snapshot\n")
        let dirtyTree = try await workspace.snapshotTreeAsync(at: checkout, baseline: baseline, index: indexURL)
        XCTAssertNotEqual(cleanTree, dirtyTree)
        XCTAssertFalse(FileManager.default.fileExists(atPath: indexURL.path))

        // WorkspaceCleanup.collectCandidates partitions disposable worktrees vs. artifacts and preserves checkouts.
        let cleanupDir = temporary.appendingPathComponent("cleanup-candidates")
        try FileManager.default.createDirectory(at: cleanupDir, withIntermediateDirectories: true)
        for name in ["worktree-a", "verify-b", "review-c", "flow-pr-d.md", "checkout-keep", "records.json"] {
            try Data().write(to: cleanupDir.appendingPathComponent(name))
        }
        let candidates = try WorkspaceCleanup.collectCandidates(in: cleanupDir)
        XCTAssertEqual(candidates.worktrees.map(\.lastPathComponent), ["verify-b", "worktree-a"])
        XCTAssertEqual(candidates.artifacts.map(\.lastPathComponent), ["flow-pr-d.md", "review-c"])
    }
}
