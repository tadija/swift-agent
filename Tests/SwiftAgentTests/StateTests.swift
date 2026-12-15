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
}
