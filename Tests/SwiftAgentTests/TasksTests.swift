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

    func testDisabledReportsSkipGenerationAndTemplateValidation() async throws {
        try setupTasks(["001-first"])
        try write("tasks/task-report-template.md", "{{invalid}}")
        try write("tasks/tasks-report.md", "Existing summary")
        var config = Configuration()
        config.tasks.enabled = true
        config.tasks.generateReports = false
        config.verification = []
        config.limits.maxIterations = 3
        let records = try await Runner().execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: [
                FakeHarness { _ in
                    CommandResult(status: 0, output: "Verify workspace\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
                }
            ]
        ).records
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.outcome, .completed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/done/001-first.md").path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/001-first-report.md").path))
        XCTAssertEqual(
            try String(contentsOf: checkout.appendingPathComponent("tasks/tasks-report.md"), encoding: .utf8),
            "Existing summary")
        try FileManager.default.removeItem(at: checkout.appendingPathComponent("tasks/tasks-report.md"))
        let empty = try await Runner().execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: [
                FakeHarness { _ in
                    XCTFail("Empty queue must not execute");
                    return self.success()
                }
            ]
        ).records
        XCTAssertTrue(empty.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/tasks-report.md").path))
    }

    func testCustomReportTemplateIsFrozenAndNeverExecuted() async throws {
        try setupTasks(["001-first"])
        try write(
            "tasks/task-report-template.md",
            "# {{task_id}}\n{{outcome}} / {{attempts}}\n{{summary}}\n{{git_message}}\n{{verification}}\n{{detail}}")
        var config = Configuration()
        config.tasks.enabled = true
        config.verification = []
        config.limits.maxIterations = 3
        let records = try await Runner().execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: [
                FakeHarness { _ in
                    CommandResult(
                        status: 0, output: "Verify {{outcome}} literally\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
                }
            ]
        ).records
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.outcome, .completed)
        let report = try String(contentsOf: checkout.appendingPathComponent("tasks/001-first-report.md"), encoding: .utf8)
        XCTAssertTrue(report.hasPrefix("# 001-first\ncompleted / 1"))
        XCTAssertTrue(report.contains("Verify {{outcome}} literally"))
        XCTAssertTrue(report.contains("swag: Verify {{outcome}} literally"))
        XCTAssertFalse(report.contains("SWIFT_AGENT_MISSION_COMPLETE"))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/task-report-template.md").path))
    }

    func testReportTemplateFallbackAndInvalidOverrides() async throws {
        try setupTasks([])
        let root = checkout.appendingPathComponent("tasks")
        XCTAssertEqual(try TaskReportTemplate(root: root).markdown, TaskReportTemplate.fallback)
        let path = "tasks/task-report-template.md"
        try write(path, "Saved {{task_id}}")
        let frozen = try TaskReportTemplate(root: root)
        try write(path, "Changed {{task_id}}")
        XCTAssertEqual(frozen.render(["task_id": "001"]), "Saved 001")
        for invalid in ["  ", "{{unknown}}"] {
            try write(path, invalid)
            XCTAssertThrowsError(try TaskQueue(workspace: Workspace(at: checkout), path: "tasks"))
        }
        try Data([0xff]).write(to: checkout.appendingPathComponent(path))
        XCTAssertThrowsError(try TaskReportTemplate(root: root))
        try FileManager.default.removeItem(at: checkout.appendingPathComponent(path))
        try FileManager.default.createSymbolicLink(
            at: checkout.appendingPathComponent(path), withDestinationURL: checkout.appendingPathComponent("value.txt"))
        XCTAssertThrowsError(try TaskReportTemplate(root: root))
    }

    func testDirectoryVariantsUseCorrectPathsAndReports() async throws {
        for name in ["TASKS", ".tasks", ".TaSkS"] {
            try FileManager.default.createDirectory(
                at: checkout.appendingPathComponent(name), withIntermediateDirectories: true)
            try write(name + "/001.md", "Verify existing workspace")
            var config = Configuration()
            config.tasks.enabled = true
            config.verification = []
            let record = try await Runner().run(
                at: checkout, configuration: config,
                harness: FakeHarness { _ in
                    CommandResult(status: 0, output: "Verify workspace\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
                }, dataDirectory: data)
            XCTAssertEqual(record.outcome, .completed, record.detail ?? "")
            XCTAssertEqual(record.taskPath, name + "/wip/001.md")
            for path in ["done/001.md", "001-report.md", "tasks-report.md"] {
                XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent(name + "/" + path).path))
            }
            try FileManager.default.removeItem(at: checkout.appendingPathComponent(name))
        }
    }

    func testAmbiguousDefaultQueueAndExplicitOverride() async throws {
        for name in ["tasks", ".Tasks"] {
            try FileManager.default.createDirectory(
                at: checkout.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let workspace = try Workspace(at: checkout)
        XCTAssertThrowsError(try TaskQueue(workspace: workspace, path: "tasks"))
        let queue = try TaskQueue(workspace: workspace, path: ".Tasks")
        queue.lock.release()
    }

    func testOrderedTasksCompleteAcrossAllWorkspaceBackends() async throws {
        for backend in ["git", "git-local", "ordinary"] {
            if backend == "ordinary" { try FileManager.default.removeItem(at: checkout.appendingPathComponent(".git")) }
            if FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks").path) {
                try FileManager.default.removeItem(at: checkout.appendingPathComponent("tasks"))
            }
            try setupTasks(["002-second", "001-first", "003-third"], tracked: backend == "git")
            var config = Configuration()
            config.tasks.enabled = true
            config.workspace.delivery = backend == "git" ? .git : .local
            config.verification = ["test -s value.txt"]
            config.limits.maxIterations = 10
            var events: [ExecutionEvent] = []
            var calls = 0
            let records = try await Runner().execute(
                RunRequest(directory: checkout, configuration: config, dataDirectory: data),
                harnesses: [
                    FakeHarness { cwd in
                        calls += 1
                        try self.write("value.txt", "task \(calls)", at: cwd)
                        return CommandResult(status: 0, output: "Fulfill task\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
                    }
                ], onEvent: { events.append($0) }
            ).records
            let report = try String(contentsOf: checkout.appendingPathComponent("tasks/001-first-report.md"), encoding: .utf8)
            XCTAssertTrue(report.contains("Outcome: completed"))
            XCTAssertTrue(report.contains("Fulfill task"))
            XCTAssertTrue(report.contains("test -s value.txt"))
            XCTAssertTrue(report.contains(backend == "git" ? "## Git message\n" : "## Git message proposal"))
            if let commit = records.first?.commit { XCTAssertTrue(report.contains(commit)) }
            let summary = try String(contentsOf: checkout.appendingPathComponent("tasks/tasks-report.md"), encoding: .utf8)
            XCTAssertTrue(summary.contains("Completed: 3. Active: 0. Pending: 0."))
            XCTAssertTrue(summary.contains("001-first-report.md"))
            XCTAssertEqual(records.count, 3, backend)
            XCTAssertTrue(
                records.allSatisfy { $0.outcome == .completed },
                records.map { $0.detail ?? $0.outcome.rawValue }.joined(separator: ";"))
            XCTAssertEqual(
                records.compactMap(\.taskPath), ["001-first", "002-second", "003-third"].map { "tasks/wip/" + $0 + ".md" })
            XCTAssertEqual(events.filter { $0.type == .taskCompleted }.count, 3)
            XCTAssertEqual(events.last?.outcome, "tasks_empty")
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/done/003-third.md").path))
        }
    }

    func testMultiIterationTaskResumesAfterLimitAndFailure() async throws {
        try setupTasks(["001-first", "002-second"])
        var config = Configuration()
        config.tasks.enabled = true
        config.verification = []
        let partial = try await Runner().execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: [
                FakeHarness { cwd in
                    try self.write("value.txt", "partial", at: cwd)
                    return self.success()
                }
            ]
        ).records
        XCTAssertEqual(partial.first?.outcome, .changed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/wip/001-first.md").path))
        var resumed = false
        let failed = try await Runner().execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: [FakeHarness { _ in CommandResult(status: 1, output: "failed", timedOut: false) }],
            onEvent: { if $0.type == .taskResumed { resumed = true } }
        ).records
        XCTAssertTrue(resumed)
        XCTAssertEqual(failed.first?.outcome, .harnessFailed)
        let report = try String(contentsOf: checkout.appendingPathComponent("tasks/001-first-report.md"), encoding: .utf8)
        XCTAssertTrue(report.contains("harness_failed"))
        XCTAssertTrue(report.contains("Attempts: 2."), report)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/002-second-report.md").path))
        let finished = try await Runner().execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: [
                FakeHarness { _ in
                    CommandResult(status: 0, output: "Already fulfilled\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
                }
            ]
        ).records
        XCTAssertEqual(finished.first?.outcome, .completed, finished.first?.detail ?? "")
        let finalReport = try String(contentsOf: checkout.appendingPathComponent("tasks/001-first-report.md"), encoding: .utf8)
        XCTAssertTrue(finalReport.contains("Attempts: 3."), finalReport)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/done/001-first.md").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/002-second.md").path))
    }

    func testPushFailurePreservesActiveTask() async throws {
        try setupTasks(["001-first"])
        var config = Configuration()
        config.tasks.enabled = true
        config.workspace.delivery = .git
        config.git.action = .push
        config.verification = []
        let record = try await Runner().run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "done", at: cwd)
                return CommandResult(status: 0, output: "Fulfill task\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertTrue(record.terminal)
        XCTAssertNotEqual(record.outcome, .completed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/wip/001-first.md").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/done/001-first.md").path))
    }

    func testCancellationAndRejectionKeepActiveTask() async throws {
        try setupTasks(["001-first"])
        var config = Configuration()
        config.tasks.enabled = true
        config.verification = []
        let cancelled = try await withCLISignals {
            try await Runner().run(
                at: checkout, configuration: config,
                harness: FakeHarness { _ in
                    CLISignals.requested = SIGTERM
                    return self.success()
                }, dataDirectory: data)
        }
        XCTAssertEqual(cancelled.outcome, .cancelled)
        CLISignals.requested = 0
        let rejected = try await Runner().run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "candidate", at: cwd)
                return CommandResult(status: 0, output: "Fulfill task\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data,
            reviewer: FakeHarness { _ in
                CommandResult(status: 0, output: #"{"accepted":false,"reason":"Incomplete"}"#, timedOut: false)
            })
        XCTAssertEqual(rejected.outcome, .reviewRejected)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/wip/001-first.md").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/done/001-first.md").path))
    }

    func testUnchangedCompletedTasksDoNotTriggerSaturation() async throws {
        try setupTasks(["001-first", "002-second", "003-third"])
        var config = Configuration()
        config.tasks.enabled = true
        config.verification = []
        config.limits.maxIterations = 5
        let records = try await Runner().execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: [
                FakeHarness { _ in
                    CommandResult(status: 0, output: "Already fulfilled\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
                }
            ]
        ).records
        XCTAssertEqual(records.count, 3)
        XCTAssertTrue(records.allSatisfy { $0.outcome == .completed })
    }

    func testSuccessfulPushCompletesTaskWithoutCommittingQueueMoves() async throws {
        try setupTasks(["001-first"], tracked: true)
        let baseline = try git(["rev-parse", "HEAD"])
        let remote = temporary.appendingPathComponent("remote.git")
        try git(["init", "--bare", remote.path])
        try git(["remote", "add", "origin", remote.path])
        var config = Configuration()
        config.tasks.enabled = true
        config.workspace.delivery = .git
        config.git.action = .push
        config.git.branch = "task-results"
        config.verification = []
        let record = try await Runner().run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "done", at: cwd)
                return CommandResult(status: 0, output: "Fulfill task\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .completed, record.detail ?? "")
        XCTAssertEqual(try git(["diff", "--name-only", baseline, "task-results"]), "value.txt")
        XCTAssertEqual(try git(["--git-dir=" + remote.path, "rev-parse", "refs/heads/task-results"]), record.commit)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/done/001-first.md").path))
    }

    func testDoneCollisionIsTerminalAndPreservesActiveTaskAfterDelivery() async throws {
        try setupTasks(["001-first"])
        try FileManager.default.createDirectory(
            at: checkout.appendingPathComponent("tasks/done"), withIntermediateDirectories: true)
        try write("tasks/done/001-first.md", "Previously completed")
        var config = Configuration()
        config.tasks.enabled = true
        config.verification = []
        let record = try await Runner().run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "delivered", at: cwd)
                return CommandResult(status: 0, output: "Fulfill task\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .taskTransitionFailed)
        XCTAssertTrue(record.terminal)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/wip/001-first.md").path))
        XCTAssertEqual(
            try String(contentsOf: checkout.appendingPathComponent("tasks/done/001-first.md"), encoding: .utf8),
            "Previously completed")
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "delivered")
    }

    func testCustomQueueRootCannotBecomeCandidateFile() async throws {
        let path = "assignments[1]"
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent(path), withIntermediateDirectories: true)
        try write(path + "/001.md", "Fulfill assignment")
        var config = Configuration()
        config.tasks.enabled = true
        config.tasks.dir = path
        config.workspace.delivery = .git
        config.verification = []
        let record = try await Runner().run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write(path, "Replace queue root", at: cwd)
                return CommandResult(status: 0, output: "Complete\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .rejected)
        XCTAssertTrue(record.detail?.contains("protected path") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent(path + "/wip/001.md").path))
        XCTAssertNil(record.commit)
    }

    func testLockCollisionInvalidPathsAndNoOverwrite() async throws {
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

    func testInspectRetryAndSkipActiveTask() async throws {
        try setupTasks(["001-first", "002-second"])
        let repo = try Workspace(at: checkout)
        let queue = try TaskQueue(workspace: repo, path: "tasks")
        defer { queue.lock.release() }
        XCTAssertNil(try queue.retryActive())
        XCTAssertNil(try queue.skipActive())
        let report = checkout.appendingPathComponent("tasks/tasks-report.md")
        try queue.summary()
        XCTAssertFalse(try String(contentsOf: report, encoding: .utf8).contains("## Skipped"))

        _ = try queue.next()
        var snapshot = try TaskQueue.inspect(workspace: repo, path: "tasks")
        XCTAssertEqual(snapshot.active, ["001-first.md"])
        XCTAssertEqual(snapshot.pending, ["002-second.md"])

        XCTAssertEqual(try queue.retryActive(), "001-first.md")
        snapshot = try TaskQueue.inspect(workspace: repo, path: "tasks")
        XCTAssertEqual(snapshot.active, [])
        XCTAssertEqual(snapshot.pending, ["001-first.md", "002-second.md"])

        _ = try queue.next()
        XCTAssertEqual(try queue.skipActive(), "001-first.md")
        snapshot = try TaskQueue.inspect(workspace: repo, path: "tasks")
        XCTAssertEqual(snapshot.active, [])
        XCTAssertEqual(snapshot.pending, ["002-second.md"])
        XCTAssertEqual(snapshot.skipped, ["001-first.md"])
        XCTAssertTrue(try String(contentsOf: report, encoding: .utf8).contains("## Skipped\n- 001-first.md"))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/skipped/001-first.md").path))

        // Refuses overwrite if destination already exists in skipped/.
        _ = try queue.next()
        try write("tasks/skipped/002-second.md", "Already skipped")
        XCTAssertThrowsError(try queue.skipActive())
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/wip/002-second.md").path))
    }

    func testTaskAddGeneratesSequentialNumberedMarkdownFiles() async throws {
        try setupTasks(["002-existing"])
        let repo = try Workspace(at: checkout)
        let queue = try TaskQueue(workspace: repo, path: "tasks")
        defer { queue.lock.release() }
        let created = try queue.add(title: "Fix Edge Case in Parser!", body: "Handle empty lines cleanly.")
        XCTAssertEqual(created, "003-fix-edge-case-in-parser.md")
        let content = try String(contentsOf: checkout.appendingPathComponent("tasks/" + created), encoding: .utf8)
        XCTAssertEqual(content, "# Fix Edge Case in Parser!\n\nHandle empty lines cleanly.\n")
        try FileManager.default.moveItem(
            at: checkout.appendingPathComponent("tasks/" + created),
            to: checkout.appendingPathComponent("tasks/done/" + created))
        try FileManager.default.removeItem(at: checkout.appendingPathComponent("tasks/002-existing.md"))
        XCTAssertEqual(try queue.add(title: "Follow up"), "004-follow-up.md")
        XCTAssertThrowsError(try queue.add(title: "  "))
    }

    func testTasksQueueComposesWithIOWorkspaceMode() async throws {
        try setupTasks(["001-translate"])
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent("input"), withIntermediateDirectories: true)
        try write("input/source.txt", "hello world\n")

        var config = Configuration(agent: .testAgent)
        config.workspace.mode = .io
        config.workspace.delivery = .local
        config.tasks.enabled = true
        config.tasks.generateReports = false
        config.limits.maxIterations = 2
        config.verification = ["test -s output/translated.txt"]
        config.baseline = []

        let rendered = try Runner(agent: .testAgent).prompt(at: checkout, configuration: config)
        XCTAssertTrue(rendered.contains("Only output artifacts are delivered"))
        XCTAssertTrue(rendered.contains("configured queue is tasks/"))

        let result = try await Runner(agent: .testAgent).execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: [
                FakeHarness { cwd in
                    let source = try String(contentsOf: cwd.appendingPathComponent("input/source.txt"), encoding: .utf8)
                    try self.write("output/translated.txt", source.uppercased(), at: cwd)
                    return CommandResult(
                        status: 0, output: "Translate input file\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
                }
            ])
        XCTAssertEqual(result.stopReason, .queueEmpty)
        XCTAssertEqual(result.records.map(\.mode), [.io])
        XCTAssertEqual(result.records.map(\.outcome), [.completed])
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: checkout.appendingPathComponent("tasks/done/001-translate.md").path))
        XCTAssertEqual(
            try String(contentsOf: checkout.appendingPathComponent("output/translated.txt"), encoding: .utf8), "HELLO WORLD\n")
    }
}
