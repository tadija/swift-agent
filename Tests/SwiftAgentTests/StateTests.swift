import Synchronization
import XCTest
@testable import SwiftAgentKit

final class StateTests: XCTestCase {
    func testLegacyRecordDecodingUsesDocumentedDefaults() throws {
        let missingFields = """
            {
              "id": "rec-1",
              "repository": "/tmp/repo",
              "branch": "main",
              "started": 0,
              "outcome": "committed"
            }
            """
        let first = try JSONDecoder().decode(Record.self, from: Data(missingFields.utf8))
        XCTAssertEqual(first.id, "rec-1")
        XCTAssertEqual(first.sessionID, "rec-1")
        XCTAssertEqual(first.harness, "unknown")
        XCTAssertFalse(first.terminal)
        XCTAssertTrue(first.phaseSeconds.isEmpty)
        XCTAssertEqual(first.delivery, .git)
        XCTAssertEqual(first.mode, .standard)
        XCTAssertTrue(first.paths.isEmpty)
        XCTAssertTrue(first.baselineChecks.isEmpty)
        XCTAssertTrue(first.checks.isEmpty)

        let nullFields = """
            {
              "id": "rec-2",
              "sessionID": null,
              "harness": null,
              "terminal": null,
              "phaseSeconds": null,
              "delivery": null,
              "mode": null,
              "repository": "/tmp/repo",
              "branch": "main",
              "started": 0,
              "outcome": "changed"
            }
            """
        let second = try JSONDecoder().decode(Record.self, from: Data(nullFields.utf8))
        XCTAssertEqual(second.sessionID, "rec-2")
        XCTAssertEqual(second.harness, "unknown")
        XCTAssertFalse(second.terminal)
        XCTAssertTrue(second.phaseSeconds.isEmpty)
        XCTAssertEqual(second.delivery, .git)
        XCTAssertEqual(second.mode, .standard)
    }

    func testLegacyRecordDecodingRejectsInvalidTypesAndMissingRequiredFields() {
        let invalidTypes = [
            #"{"id":"rec","repository":"/tmp/r","branch":"main","started":0,"outcome":"ok","terminal":"yes"}"#,
            #"{"id":"rec","repository":"/tmp/r","branch":"main","started":0,"outcome":"ok","sessionID":123}"#,
            #"{"id":"rec","repository":"/tmp/r","branch":"main","started":0,"outcome":"ok","phaseSeconds":["bad"]}"#,
            #"{"id":"rec","repository":"/tmp/r","branch":"main","started":0}"#,
            #"{"repository":"/tmp/r","branch":"main","started":0,"outcome":"ok"}"#,
        ]
        for json in invalidTypes { XCTAssertThrowsError(try JSONDecoder().decode(Record.self, from: Data(json.utf8)), json) }
    }

    func testHistorySkipsCorruptArchivalRecordWhileLatestRemainsStrict() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspaceDir = root.appendingPathComponent("workspace")
        let dataDir = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
        let store = try StateStore(repository: Workspace(at: workspaceDir), dataDirectory: dataDir)
        let valid = Record(
            id: "valid-record", sessionID: "sess-1", harness: "fixture", repository: workspaceDir.path, branch: "workspace",
            started: Date(), outcome: .changed)
        try store.save(valid)
        try Data("{corrupt".utf8).write(to: store.directory.appendingPathComponent("broken-record.json"))
        let history = try store.history()
        XCTAssertEqual(history.map(\.id), ["valid-record"])
        XCTAssertEqual(try store.latest?.id, "valid-record")
    }

    func testHistoryIndexLimitRecentAndPruneProtectLatestAndRunningRecords() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspaceDir = root.appendingPathComponent("workspace")
        let dataDir = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
        let store = try StateStore(repository: Workspace(at: workspaceDir), dataDirectory: dataDir)

        for index in 1...4 {
            let record = Record(
                id: "rec-\(index)", sessionID: "sess-\(index)", harness: "fixture", repository: workspaceDir.path,
                branch: index == 2 ? "other" : "main", started: Date(timeIntervalSince1970: Double(index * 100)),
                outcome: index == 1 ? .running : .committed)
            try store.save(record)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("index.json").path))
        XCTAssertEqual(try store.history(limit: 2).map(\.id), ["rec-4", "rec-3"])
        XCTAssertEqual(try store.recent(branch: "main").map(\.id), ["rec-4", "rec-3", "rec-1"])

        // Prune keeping newest 1: rec-4 (newest + latest) and rec-1 (running) are preserved; rec-3 & rec-2 removed.
        let rec2Log = try XCTUnwrap(store.saveLog("rec-2 diagnostic log", for: "rec-2"))
        let rec4Log = try XCTUnwrap(store.saveLog("rec-4 diagnostic log", for: "rec-4"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rec2Log.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rec4Log.path))

        let removed = try store.prune(keeping: 1)
        XCTAssertEqual(removed, 2)
        XCTAssertEqual(try store.history().map(\.id), ["rec-4", "rec-1"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: rec2Log.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rec4Log.path))
    }

    func testIntermediatePhaseSavesDoNotRewriteHistoryIndex() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspaceDir = root.appendingPathComponent("workspace")
        let dataDir = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
        let store = try StateStore(repository: Workspace(at: workspaceDir), dataDirectory: dataDir)

        var record = Record(
            id: "phase-rec", sessionID: "sess-phase", harness: "fixture", repository: workspaceDir.path, branch: "main",
            started: Date(), outcome: .running)
        try store.save(record)
        let indexPath = store.directory.appendingPathComponent("index.json").path
        let initialInode = (try FileManager.default.attributesOfItem(atPath: indexPath)[.systemFileNumber] as? NSNumber)?
            .uint64Value
        XCTAssertNotNil(initialInode)

        for phase in ["Setup", "Baseline", "Harness", "Verification"] {
            record.phase = phase
            try store.save(record)
        }
        let afterPhasesInode = (try FileManager.default.attributesOfItem(atPath: indexPath)[.systemFileNumber] as? NSNumber)?
            .uint64Value
        XCTAssertEqual(afterPhasesInode, initialInode)
        XCTAssertEqual(try store.latest?.phase, "Verification")
        XCTAssertEqual(try store.history().map(\.id), ["phase-rec"])
    }

    func testReadOnlyHistoryAndRecentDoNotMutateIndexFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspaceDir = root.appendingPathComponent("workspace")
        let dataDir = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
        let store = try StateStore(repository: Workspace(at: workspaceDir), dataDirectory: dataDir)

        let first = Record(
            id: "rec-a", sessionID: "sess-a", harness: "fixture", repository: workspaceDir.path, branch: "main",
            started: Date(timeIntervalSince1970: 100), outcome: .committed)
        try store.save(first)
        let indexURL = store.directory.appendingPathComponent("index.json")
        let beforeData = try Data(contentsOf: indexURL)
        let beforeInode = (try FileManager.default.attributesOfItem(atPath: indexURL.path)[.systemFileNumber] as? NSNumber)?
            .uint64Value

        // Drop a second record directly on disk without updating index.json (simulating a concurrent writer).
        let second = Record(
            id: "rec-b", sessionID: "sess-b", harness: "fixture", repository: workspaceDir.path, branch: "main",
            started: Date(timeIntervalSince1970: 200), outcome: .committed)
        try JSONEncoder().encode(second).write(to: store.directory.appendingPathComponent("rec-b.json"))

        XCTAssertEqual(try store.history().map(\.id), ["rec-b", "rec-a"])
        XCTAssertEqual(try store.recent(branch: "main").map(\.id), ["rec-b", "rec-a"])
        XCTAssertEqual(try Data(contentsOf: indexURL), beforeData)
        let afterInode = (try FileManager.default.attributesOfItem(atPath: indexURL.path)[.systemFileNumber] as? NSNumber)?
            .uint64Value
        XCTAssertEqual(afterInode, beforeInode)
    }

    func testCleanRemovesAbandonedWorktreesAndArtifactsAndRefusesActiveLock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspaceDir = root.appendingPathComponent("workspace")
        let dataDir = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)

        let workspace = try Workspace(at: workspaceDir)
        let store = try StateStore(repository: workspace, dataDirectory: dataDir)
        let abandonedWT = store.directory.appendingPathComponent("worktree-old")
        let abandonedReview = store.directory.appendingPathComponent("review-old")
        let retainedCheckout = store.directory.appendingPathComponent("checkout-user")
        try FileManager.default.createDirectory(at: abandonedWT, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: abandonedReview, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: retainedCheckout, withIntermediateDirectories: true)
        try Data("temp".utf8).write(to: store.directory.appendingPathComponent("patch-old"))

        let runner = Runner(agent: .generic)
        // Dry-run reports candidates without deleting them.
        let dryReport = try runner.clean(at: workspaceDir, dataDirectory: dataDir, dryRun: true)
        XCTAssertTrue(dryReport.dryRun)
        XCTAssertEqual(dryReport.removedWorktrees.map { URL(fileURLWithPath: $0).lastPathComponent }, ["worktree-old"])
        XCTAssertEqual(
            dryReport.removedArtifacts.map { URL(fileURLWithPath: $0).lastPathComponent }.sorted(), ["patch-old", "review-old"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: abandonedWT.path))

        // Active lock blocks cleanup.
        let lock = try RepositoryLock(at: workspace.commonDirectory.appendingPathComponent("swag.lock"))
        XCTAssertThrowsError(try runner.clean(at: workspaceDir, dataDirectory: dataDir))
        lock.release()

        // Live clean removes disposable worktrees and artifacts while preserving checkout-* directories.
        let report = try runner.clean(at: workspaceDir, dataDirectory: dataDir, dryRun: false)
        XCTAssertFalse(report.dryRun)
        XCTAssertEqual(report.removedWorktrees.map { URL(fileURLWithPath: $0).lastPathComponent }, ["worktree-old"])
        XCTAssertEqual(report.removedArtifacts.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandonedWT.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandonedReview.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: retainedCheckout.path))
    }

    func testCleanAsyncMatchesSyncForDryRunLockAndGitWorktreeRemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repoDir = root.appendingPathComponent("repo")
        let dataDir = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        let commands = CommandRunner()
        for args in [
            ["init", "-b", "main"],
            [
                "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m",
                "Initial",
            ],
        ] { XCTAssertEqual(try commands.run("/usr/bin/env", ["git"] + args, cwd: repoDir).status, 0) }

        let workspace = try await Workspace.open(at: repoDir)
        let store = try await StateStore.openAsync(repository: workspace, dataDirectory: dataDir)
        let disposableWT = store.directory.appendingPathComponent("worktree-async-old")
        XCTAssertEqual(
            try commands.run("/usr/bin/env", ["git", "worktree", "add", "--detach", disposableWT.path], cwd: repoDir).status, 0)
        let artifact = store.directory.appendingPathComponent("patch-async-old")
        try Data("temp".utf8).write(to: artifact)

        let runner = Runner(agent: .generic)
        let dryReport = try await runner.cleanAsync(at: repoDir, dataDirectory: dataDir, dryRun: true)
        XCTAssertTrue(dryReport.dryRun)
        XCTAssertEqual(dryReport.removedWorktrees.map { URL(fileURLWithPath: $0).lastPathComponent }, ["worktree-async-old"])
        XCTAssertEqual(dryReport.removedArtifacts.map { URL(fileURLWithPath: $0).lastPathComponent }, ["patch-async-old"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: disposableWT.path))

        let lock = try RepositoryLock(at: workspace.commonDirectory.appendingPathComponent("swag.lock"))
        await assertThrowsAsync { try await runner.cleanAsync(at: repoDir, dataDirectory: dataDir) }
        lock.release()

        let report = try await runner.cleanAsync(at: repoDir, dataDirectory: dataDir, dryRun: false)
        XCTAssertFalse(report.dryRun)
        XCTAssertEqual(report.removedWorktrees.map { URL(fileURLWithPath: $0).lastPathComponent }, ["worktree-async-old"])
        XCTAssertEqual(report.removedArtifacts.map { URL(fileURLWithPath: $0).lastPathComponent }, ["patch-async-old"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: disposableWT.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: artifact.path))
        let worktreeList = try commands.run("/usr/bin/env", ["git", "worktree", "list", "--porcelain"], cwd: repoDir).output
        XCTAssertFalse(worktreeList.contains(disposableWT.path))
    }

    func testMaxHistoryRecordsAutoPrunesDuringSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspaceDir = root.appendingPathComponent("workspace")
        let dataDir = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)

        var config = Configuration(agent: .generic)
        config.mission.name = "documentation"
        config.workspace.delivery = .local
        config.verification = []
        config.limits.maxIterations = 4
        config.limits.maxHistoryRecords = 2
        final class CounterHarness: HarnessAdapter {
            let name = "counter"
            let counter = Mutex(0)
            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult {
                let n = counter.withLock { c -> Int in
                    c += 1
                    return c
                }
                try Data("run \(n)\n".utf8).write(to: cwd.appendingPathComponent("note.txt"))
                return CommandResult(status: 0, output: "Update \(n)", timedOut: false)
            }
        }
        let runner = Runner(agent: .generic)
        let result = try await runner.execute(
            RunRequest(directory: workspaceDir, configuration: config, dataDirectory: dataDir), harnesses: [CounterHarness()])
        XCTAssertEqual(result.records.count, 4)
        let remaining = try runner.history(at: workspaceDir, dataDirectory: dataDir)
        XCTAssertEqual(remaining.count, 2)
    }

    func testRecordLookupByPrefixLogLoadingAndCachedTokenUsageFormatting() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspaceDir = root.appendingPathComponent("workspace")
        let dataDir = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)

        let store = try StateStore(repository: Workspace(at: workspaceDir), dataDirectory: dataDir)
        var first = Record(
            id: "aa111111-0000-0000-0000-000000000001", sessionID: "sess-1", harness: "anthropic",
            repository: workspaceDir.path, branch: "main", started: Date(timeIntervalSince1970: 100), outcome: .committed,
            usage: TokenUsage(inputTokens: 1200, outputTokens: 300, turns: 3, cachedInputTokens: 900))
        first.logPath = store.saveLog("line1\nline2\nline3", for: first.id)?.path
        try store.save(first)
        let second = Record(
            id: "aa222222-0000-0000-0000-000000000002", sessionID: "sess-1", harness: "openai", repository: workspaceDir.path,
            branch: "main", started: Date(timeIntervalSince1970: 200), outcome: .changed)
        try store.save(second)

        let runner = Runner(agent: .generic)
        XCTAssertEqual(try runner.record(id: nil, at: workspaceDir, dataDirectory: dataDir)?.id, second.id)
        let matched = try XCTUnwrap(try runner.record(id: "aa11", at: workspaceDir, dataDirectory: dataDir))
        XCTAssertEqual(matched.id, first.id)
        XCTAssertEqual(matched.usage?.cachedInputTokens, 900)
        XCTAssertEqual(matched.usage?.formattedSummary, "3 turn(s), 1200 input (900 cached) / 300 output tokens")
        XCTAssertEqual(try runner.log(for: matched, at: workspaceDir, dataDirectory: dataDir), "line1\nline2\nline3")
        XCTAssertEqual(AgentCLI.applyTail("line1\nline2\nline3", lines: 2), "line2\nline3")

        XCTAssertThrowsError(try runner.record(id: "aa", at: workspaceDir, dataDirectory: dataDir))
        XCTAssertThrowsError(try runner.record(id: "zz99", at: workspaceDir, dataDirectory: dataDir))
        XCTAssertThrowsError(try runner.record(id: "../bad", at: workspaceDir, dataDirectory: dataDir))
    }
}
