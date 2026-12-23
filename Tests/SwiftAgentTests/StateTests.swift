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
            #"{"id":"rec","repository":"/tmp/r","branch":"main","started":0,"outcome":"committed","terminal":"yes"}"#,
            #"{"id":"rec","repository":"/tmp/r","branch":"main","started":0,"outcome":"committed","sessionID":123}"#,
            #"{"id":"rec","repository":"/tmp/r","branch":"main","started":0,"outcome":"committed","phaseSeconds":["bad"]}"#,
            #"{"id":"rec","repository":"/tmp/r","branch":"main","started":"not-a-date","outcome":"committed"}"#,
            #"{"id":"rec","repository":"/tmp/r","branch":"main","started":true,"outcome":"committed"}"#,
            #"{"id":"rec","repository":"/tmp/r","branch":"main","started":0,"finished":"not-a-date","outcome":"committed"}"#,
            #"{"id":"rec","repository":"/tmp/r","branch":"main","started":0,"finished":true,"outcome":"committed"}"#,
            #"{"id":"rec","repository":"/tmp/r","branch":"main","started":0}"#,
            #"{"repository":"/tmp/r","branch":"main","started":0,"outcome":"committed"}"#,
        ]
        for json in invalidTypes {
            XCTAssertThrowsError(try JSONDecoder().decode(Record.self, from: Data(json.utf8)), json)
            XCTAssertThrowsError(try StateStore.makeDecoder().decode(Record.self, from: Data(json.utf8)), json)
        }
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

    func testStateStoreEnforcesPrivatePermissionsOnPersistedStateFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspaceDir = root.appendingPathComponent("workspace")
        let dataDir = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)

        let store = try StateStore(repository: Workspace(at: workspaceDir), dataDirectory: dataDir)
        var record = Record(
            id: "priv-1", sessionID: "sess-priv", harness: "fixture", repository: workspaceDir.path, branch: "main",
            started: Date(), outcome: .committed)
        record.logPath = store.saveLog("private log output", for: record.id)?.path
        try store.save(record)
        try store.own(branch: "agent/priv", commit: "deadbeef")
        let checkpoint = FlowCheckpoint(
            id: "flow-priv", flowName: "sample", delivery: .git, finalAction: .none, branch: "agent/priv", base: "main",
            status: .running, currentStageName: "plan", stages: [FlowStageCheckpoint(name: "plan", status: .running)])
        try store.saveFlowCheckpoint(checkpoint)

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: store.directory.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        for filename in ["priv-1.json", "latest.json", "index.json", "priv-1.log", "branches.json", "flow.json"] {
            let path = store.directory.appendingPathComponent(filename).path
            let attrs = try FileManager.default.attributesOfItem(atPath: path)
            XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600, filename)
        }
    }

    func testLoadLogConfinesLogPathToStateDirectoryAndRejectsSymlinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspaceDir = root.appendingPathComponent("workspace")
        let dataDir = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)

        let store = try StateStore(repository: Workspace(at: workspaceDir), dataDirectory: dataDir)
        let outsideFile = root.appendingPathComponent("outside-secret.txt")
        try Data("top-secret".utf8).write(to: outsideFile)
        let siblingDir = URL(fileURLWithPath: store.directory.path + "-sibling")
        try FileManager.default.createDirectory(at: siblingDir, withIntermediateDirectories: true)
        let siblingFile = siblingDir.appendingPathComponent("secret.log")
        try Data("sibling-secret".utf8).write(to: siblingFile)

        let externalSymlink = store.directory.appendingPathComponent("escape.log")
        try FileManager.default.createSymbolicLink(at: externalSymlink, withDestinationURL: outsideFile)
        let danglingSymlink = store.directory.appendingPathComponent("dangling.log")
        try FileManager.default.createSymbolicLink(
            at: danglingSymlink, withDestinationURL: root.appendingPathComponent("missing-target.txt"))
        let internalTarget = store.directory.appendingPathComponent("internal.txt")
        try Data("internal".utf8).write(to: internalTarget)
        let internalSymlink = store.directory.appendingPathComponent("internal-link.log")
        try FileManager.default.createSymbolicLink(at: internalSymlink, withDestinationURL: internalTarget)
        let nestedDir = store.directory.appendingPathComponent("subdir")
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)

        func makeRecord(id: String = "rec-log", logPath: String?) -> Record {
            Record(
                id: id, sessionID: "sess", harness: "fixture", repository: workspaceDir.path, branch: "main", started: Date(),
                outcome: .committed, logPath: logPath)
        }

        let savedURL = try XCTUnwrap(store.saveLog("safe log", for: "rec-ok"))
        XCTAssertEqual(try store.loadLog(for: makeRecord(id: "rec-ok", logPath: savedURL.path)), "safe log")
        XCTAssertNil(try store.loadLog(for: makeRecord(id: "missing-ok", logPath: nil)))
        XCTAssertNil(
            try store.loadLog(for: makeRecord(logPath: store.directory.appendingPathComponent("nonexistent.log").path)))

        let rejectedPaths = [
            outsideFile.path, root.appendingPathComponent("nonexistent-outside.log").path,
            store.directory.path + "/../outside-secret.txt", siblingFile.path, "outside-secret.txt", store.directory.path,
            externalSymlink.path, danglingSymlink.path, internalSymlink.path, nestedDir.path,
        ]
        for badPath in rejectedPaths { XCTAssertThrowsError(try store.loadLog(for: makeRecord(logPath: badPath)), badPath) }
        XCTAssertThrowsError(try store.loadLog(for: makeRecord(id: "../outside-secret", logPath: nil)))
        XCTAssertNil(store.saveLog("nope", for: "../escape"))
        XCTAssertThrowsError(try store.save(makeRecord(id: "../escape", logPath: nil)))
    }

    func testStateStoreEncodesISO8601DatesAndDecodesLegacyNumericDates() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspaceDir = root.appendingPathComponent("workspace")
        let dataDir = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)

        let store = try StateStore(repository: Workspace(at: workspaceDir), dataDirectory: dataDir)
        let started = Date(timeIntervalSince1970: 1_735_000_000.25)  // 2024-12-24T00:26:40.250Z
        let finished = Date(timeIntervalSince1970: 1_735_000_045)  // 2024-12-24T00:27:25.000Z
        let isoRecord = Record(
            id: "rec-iso", sessionID: "sess-iso", harness: "fixture", repository: workspaceDir.path, branch: "main",
            started: started, finished: finished, outcome: .committed)
        try store.save(isoRecord)

        // Verify persisted JSON uses ISO-8601 strings across <id>.json, latest.json, index.json, and flow.json.
        for filename in ["rec-iso.json", "latest.json"] {
            let raw = try Data(contentsOf: store.directory.appendingPathComponent(filename))
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            XCTAssertEqual(obj["started"] as? String, "2024-12-24T00:26:40.250Z", filename)
            XCTAssertEqual(obj["finished"] as? String, "2024-12-24T00:27:25.000Z", filename)

            // Readable by StateStore.makeDecoder(), standard ISO-8601 JSONDecoder, and default JSONDecoder.
            let isoDecoder = JSONDecoder()
            isoDecoder.dateDecodingStrategy = .iso8601
            XCTAssertEqual(
                try isoDecoder.decode(Record.self, from: raw).started.timeIntervalSince1970, started.timeIntervalSince1970,
                accuracy: 0.001)
            XCTAssertEqual(
                try XCTUnwrap(try JSONDecoder().decode(Record.self, from: raw).finished).timeIntervalSince1970,
                finished.timeIntervalSince1970, accuracy: 0.001)
            XCTAssertEqual(
                try StateStore.makeDecoder().decode(Record.self, from: raw).started.timeIntervalSince1970,
                started.timeIntervalSince1970, accuracy: 0.001)
        }
        let indexObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: store.directory.appendingPathComponent("index.json")))
                as? [String: [String: Any]])
        XCTAssertEqual(indexObj["rec-iso.json"]?["started"] as? String, "2024-12-24T00:26:40.250Z")

        let checkpoint = FlowCheckpoint(
            id: "flow-iso", flowName: "sample", delivery: .git, finalAction: .none, branch: "agent/iso", base: "main",
            status: .completed, stages: [FlowStageCheckpoint(name: "plan", status: .completed)], started: started,
            updated: finished, finished: finished)
        try store.saveFlowCheckpoint(checkpoint)
        let flowObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: store.directory.appendingPathComponent("flow.json")))
                as? [String: Any])
        XCTAssertEqual(flowObj["started"] as? String, "2024-12-24T00:26:40.250Z")
        XCTAssertEqual(
            try XCTUnwrap(try store.flowCheckpoint).started.timeIntervalSince1970, started.timeIntervalSince1970,
            accuracy: 0.001)

        // Whole-second ISO-8601 checkpoints written by earlier versions continue to decode cleanly.
        let legacyWholeSecondFlow = try String(contentsOf: store.directory.appendingPathComponent("flow.json"), encoding: .utf8)
            .replacingOccurrences(of: ".250Z", with: "Z").replacingOccurrences(of: ".000Z", with: "Z")
        try Data(legacyWholeSecondFlow.utf8).write(to: store.directory.appendingPathComponent("flow.json"))
        XCTAssertEqual(try XCTUnwrap(try store.flowCheckpoint).started.timeIntervalSince1970, 1_735_000_000, accuracy: 0.001)

        // Write legacy numeric Foundation dates directly into <id>.json, latest.json, and index.json.
        let legacyStarted = Date(timeIntervalSince1970: 1_700_000_000)
        let legacyFinished = Date(timeIntervalSince1970: 1_700_000_030)
        let legacyRecordJSON = """
            {
              "id": "rec-legacy",
              "sessionID": "sess-legacy",
              "harness": "fixture",
              "repository": "\(workspaceDir.path)",
              "branch": "main",
              "started": \(legacyStarted.timeIntervalSinceReferenceDate),
              "finished": \(legacyFinished.timeIntervalSinceReferenceDate),
              "outcome": "committed"
            }
            """
        try Data(legacyRecordJSON.utf8).write(to: store.directory.appendingPathComponent("rec-legacy.json"))
        try Data(legacyRecordJSON.utf8).write(to: store.directory.appendingPathComponent("latest.json"))

        // Also seed index.json with mixed legacy numeric + ISO-8601 entries.
        let mixedIndexJSON = """
            {
              "rec-legacy.json": {
                "id": "rec-legacy",
                "branch": "main",
                "started": \(legacyStarted.timeIntervalSinceReferenceDate),
                "filename": "rec-legacy.json"
              },
              "rec-iso.json": {
                "id": "rec-iso",
                "branch": "main",
                "started": "2024-12-24T00:26:40Z",
                "filename": "rec-iso.json"
              }
            }
            """
        try Data(mixedIndexJSON.utf8).write(to: store.directory.appendingPathComponent("index.json"))

        let decodedLatest = try XCTUnwrap(try store.latest)
        XCTAssertEqual(decodedLatest.id, "rec-legacy")
        XCTAssertEqual(decodedLatest.started.timeIntervalSince1970, legacyStarted.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(
            try XCTUnwrap(decodedLatest.finished).timeIntervalSince1970, legacyFinished.timeIntervalSince1970, accuracy: 0.001)

        XCTAssertEqual(try store.history().map(\.id), ["rec-iso", "rec-legacy"])
        XCTAssertEqual(try store.recent(branch: "main").map(\.id), ["rec-iso", "rec-legacy"])
        XCTAssertEqual(try store.record(matchingID: "rec-leg").id, "rec-legacy")
        XCTAssertEqual(try store.record(matchingID: "rec-iso").id, "rec-iso")

        // Fractional-second ISO-8601 and timezone offsets decode cleanly too.
        let fractionalJSON = """
            {
              "id": "rec-frac",
              "repository": "\(workspaceDir.path)",
              "branch": "main",
              "started": "2024-12-24T00:26:40.250Z",
              "finished": "2024-12-24T02:27:25+02:00",
              "outcome": "committed"
            }
            """
        let decodedFractional = try StateStore.makeDecoder().decode(Record.self, from: Data(fractionalJSON.utf8))
        XCTAssertEqual(decodedFractional.started.timeIntervalSince1970, 1_735_000_000.25, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(decodedFractional.finished).timeIntervalSince1970, 1_735_000_045, accuracy: 0.001)
        let decodedFractionalPlain = try JSONDecoder().decode(Record.self, from: Data(fractionalJSON.utf8))
        XCTAssertEqual(decodedFractionalPlain.started.timeIntervalSince1970, 1_735_000_000.25, accuracy: 0.001)

        // Sub-second timestamps preserve chronological order even within the same second, and exact ties sort by ID.
        let earlierSameSecond = Record(
            id: "rec-tie-z", sessionID: "s1", harness: "fixture", repository: workspaceDir.path, branch: "tie",
            started: Date(timeIntervalSince1970: 1_735_000_100.1), outcome: .committed)
        let laterSameSecond = Record(
            id: "rec-tie-a", sessionID: "s2", harness: "fixture", repository: workspaceDir.path, branch: "tie",
            started: Date(timeIntervalSince1970: 1_735_000_100.9), outcome: .committed)
        let exactTie = Record(
            id: "rec-tie-b", sessionID: "s3", harness: "fixture", repository: workspaceDir.path, branch: "tie",
            started: Date(timeIntervalSince1970: 1_735_000_100.9), outcome: .committed)
        try store.save(earlierSameSecond)
        try store.save(laterSameSecond)
        try store.save(exactTie)
        XCTAssertEqual(try store.recent(branch: "tie").map(\.id), ["rec-tie-b", "rec-tie-a", "rec-tie-z"])
    }
}
