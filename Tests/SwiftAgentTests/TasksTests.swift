import XCTest
@testable import SwiftAgentKit

final class TasksTests: RepositoryTestCase {
    private func setupTasks(_ names: [String], tracked: Bool = false) throws {
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent("tasks"), withIntermediateDirectories: true)
        for name in names { try write("tasks/" + name + ".md", "Fulfill " + name) }
        if tracked {
            try git(["add", "tasks"]);
            try git(["commit", "-m", "Add task fixtures"])
        }
    }

    func testOrderedTasksCompleteAcrossAllWorkspaceBackends() throws {
        for backend in ["git", "git-local", "ordinary"] {
            if backend == "ordinary" { try FileManager.default.removeItem(at: checkout.appendingPathComponent(".git")) }
            if FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks").path) {
                try FileManager.default.removeItem(at: checkout.appendingPathComponent("tasks"))
            }
            try setupTasks(["002-second", "001-first", "003-third"], tracked: backend == "git")
            var config = Configuration()
            config.layout = .tasks
            config.mode = backend == "git" ? .git : .local
            config.verification = ["test -s value.txt"]
            config.maxIterations = 10
            var events: [ExecutionEvent] = []
            var calls = 0
            let records = try Runner().runSession(
                at: checkout, configuration: config,
                harness: FakeHarness { cwd in
                    calls += 1
                    try self.write("value.txt", "task \(calls)", at: cwd)
                    return CommandResult(status: 0, output: "Fulfill task\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
                }, dataDirectory: data, onEvent: { events.append($0) })
            XCTAssertEqual(records.count, 3, backend)
            XCTAssertTrue(
                records.allSatisfy { $0.outcome == "completed" }, records.map { $0.detail ?? $0.outcome }.joined(separator: ";")
            )
            XCTAssertEqual(
                records.compactMap(\.taskPath), ["001-first", "002-second", "003-third"].map { "tasks/wip/" + $0 + ".md" })
            XCTAssertEqual(events.filter { $0.type == "task_completed" }.count, 3)
            XCTAssertEqual(events.last?.outcome, "tasks_empty")
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/done/003-third.md").path))
        }
    }

    func testMultiIterationTaskResumesAfterLimitAndFailure() throws {
        try setupTasks(["001-first", "002-second"])
        var config = Configuration()
        config.layout = .tasks
        config.verification = []
        let partial = try Runner().runSession(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "partial", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(partial.first?.outcome, "changed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/wip/001-first.md").path))
        var resumed = false
        let failed = try Runner().runSession(
            at: checkout, configuration: config,
            harness: FakeHarness { _ in CommandResult(status: 1, output: "failed", timedOut: false) }, dataDirectory: data,
            onEvent: { if $0.type == "task_resumed" { resumed = true } })
        XCTAssertTrue(resumed)
        XCTAssertEqual(failed.first?.outcome, "harness_failed")
        let finished = try Runner().runSession(
            at: checkout, configuration: config,
            harness: FakeHarness { _ in
                CommandResult(status: 0, output: "Already fulfilled\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertEqual(finished.first?.outcome, "completed", finished.first?.detail ?? "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/done/001-first.md").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/002-second.md").path))
    }

    func testPushFailurePreservesActiveTask() throws {
        try setupTasks(["001-first"])
        var config = Configuration()
        config.layout = .tasks
        config.mode = .git
        config.gitAction = .push
        config.verification = []
        let record = try Runner().run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "done", at: cwd)
                return CommandResult(status: 0, output: "Fulfill task\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertTrue(record.terminal)
        XCTAssertNotEqual(record.outcome, "completed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/wip/001-first.md").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/done/001-first.md").path))
    }

    func testCancellationAndRejectionKeepActiveTask() throws {
        try setupTasks(["001-first"])
        var config = Configuration()
        config.layout = .tasks
        config.verification = []
        let cancelled = try Runner().run(
            at: checkout, configuration: config,
            harness: FakeHarness { _ in
                Cancellation.requested = SIGTERM
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(cancelled.outcome, "cancelled")
        Cancellation.requested = 0
        let rejected = try Runner().run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "candidate", at: cwd)
                return CommandResult(status: 0, output: "Fulfill task\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data,
            reviewer: FakeHarness { _ in
                CommandResult(status: 0, output: #"{"accepted":false,"reason":"Incomplete"}"#, timedOut: false)
            })
        XCTAssertEqual(rejected.outcome, "review_rejected")
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/wip/001-first.md").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/done/001-first.md").path))
    }

    func testUnchangedCompletedTasksDoNotTriggerSaturation() throws {
        try setupTasks(["001-first", "002-second", "003-third"])
        var config = Configuration()
        config.layout = .tasks
        config.verification = []
        config.maxIterations = 5
        let records = try Runner().runSession(
            at: checkout, configuration: config,
            harness: FakeHarness { _ in
                CommandResult(status: 0, output: "Already fulfilled\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertEqual(records.count, 3)
        XCTAssertTrue(records.allSatisfy { $0.outcome == "completed" })
    }

    func testSuccessfulPushCompletesTaskWithoutCommittingQueueMoves() throws {
        try setupTasks(["001-first"], tracked: true)
        let baseline = try git(["rev-parse", "HEAD"])
        let remote = temporary.appendingPathComponent("remote.git")
        try git(["init", "--bare", remote.path])
        try git(["remote", "add", "origin", remote.path])
        var config = Configuration()
        config.layout = .tasks
        config.mode = .git
        config.gitAction = .push
        config.gitBranch = "task-results"
        config.verification = []
        let record = try Runner().run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "done", at: cwd)
                return CommandResult(status: 0, output: "Fulfill task\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, "completed", record.detail ?? "")
        XCTAssertEqual(try git(["diff", "--name-only", baseline, "task-results"]), "value.txt")
        XCTAssertEqual(try git(["--git-dir=" + remote.path, "rev-parse", "refs/heads/task-results"]), record.commit)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/done/001-first.md").path))
    }

    func testDoneCollisionIsTerminalAndPreservesActiveTaskAfterDelivery() throws {
        try setupTasks(["001-first"])
        try FileManager.default.createDirectory(
            at: checkout.appendingPathComponent("tasks/done"), withIntermediateDirectories: true)
        try write("tasks/done/001-first.md", "Previously completed")
        var config = Configuration()
        config.layout = .tasks
        config.verification = []
        let record = try Runner().run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "delivered", at: cwd)
                return CommandResult(status: 0, output: "Fulfill task\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, "task_transition_failed")
        XCTAssertTrue(record.terminal)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/wip/001-first.md").path))
        XCTAssertEqual(
            try String(contentsOf: checkout.appendingPathComponent("tasks/done/001-first.md"), encoding: .utf8),
            "Previously completed")
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "delivered")
    }

    func testCustomQueueRootCannotBecomeCandidateFile() throws {
        let path = "assignments[1]"
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent(path), withIntermediateDirectories: true)
        try write(path + "/001.md", "Fulfill assignment")
        var config = Configuration()
        config.layout = .tasks
        config.tasksPath = path
        config.mode = .git
        config.verification = []
        let record = try Runner().run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write(path, "Replace queue root", at: cwd)
                return CommandResult(status: 0, output: "Complete\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, "rejected")
        XCTAssertTrue(record.detail?.contains("protected path") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent(path + "/wip/001.md").path))
        XCTAssertNil(record.commit)
    }

    func testLockCollisionInvalidPathsAndNoOverwrite() throws {
        try setupTasks(["001-first"])
        let repo = try Workspace(at: checkout)
        let queue = try TaskQueue(workspace: repo, path: "tasks")
        defer { queue.lock.release() }
        XCTAssertThrowsError(try TaskQueue(workspace: repo, path: "tasks"))
        let task = try XCTUnwrap(queue.next())
        try write("tasks/done/001-first.md", "Existing")
        XCTAssertThrowsError(try queue.complete(task.url, expected: task.text))
        XCTAssertTrue(FileManager.default.fileExists(atPath: task.url.path))
        XCTAssertThrowsError(try WorkspaceFiles.validateRelativeDirectory("../tasks"))
        try write("tasks/wip/second.md", "Another active task")
        XCTAssertThrowsError(try queue.next())
    }
}
