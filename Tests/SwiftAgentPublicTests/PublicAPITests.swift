import Foundation
import Synchronization
import XCTest
import SwiftAgentKit

private struct DocumentationHarness: HarnessAdapter {
    let name = "documentation-fixture"
    let mission: String
    let path: String
    func detect(in directory: URL) async throws {}
    func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult {
        XCTAssertTrue(prompt.contains(mission))
        XCTAssertTrue(prompt.contains("Do not commit, push"))
        XCTAssertFalse(prompt.contains("correctness, reliability, warnings"))
        try Data("Documented example\n".utf8).write(to: cwd.appendingPathComponent(path))
        return CommandResult(status: 0, output: "Document the example", timedOut: false)
    }
}

final class PublicAPITests: XCTestCase {
    func testOrdinaryIOWorkspaceUsingPublicAPI() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = AgentDefinition(
            name: "Artifact Agent", executableName: "artifact-agent", mission: "Produce a report", mode: .io)
        let directory = try Workspace(at: workspace)
        XCTAssertFalse(directory.isGit)
        let config = try Configuration.load(workspace: directory, agent: agent)
        try config.validate(workspace: directory)
        let record = try await Runner(agent: agent).run(
            at: workspace, configuration: config,
            harness: DocumentationHarness(mission: "Produce a report", path: "output/report.md"),
            dataDirectory: root.appendingPathComponent("state"))
        XCTAssertEqual(record.outcome, .changed, record.detail ?? "")
        XCTAssertEqual(record.mode, .io)
        XCTAssertEqual(record.delivery, .local)
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("output/report.md").path))
    }

    func testSpecializedAgentNeedsOnlyDefinitionAndConfiguration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let checkout = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let commands = CommandRunner()
        func git(_ args: [String]) throws -> String {
            let result = try commands.run("/usr/bin/env", ["git"] + args, cwd: checkout)
            XCTAssertEqual(result.status, 0, result.output)
            return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try git(["init", "-b", "main"])
        _ = try git(["config", "user.name", "Fixture"])
        _ = try git(["config", "user.email", "fixture@example.invalid"])
        try Data("Initial\n".utf8).write(to: checkout.appendingPathComponent("README.md"))
        _ = try git(["add", "."])
        _ = try git(["commit", "-m", "Initial"])
        let mission = "Improve one documentation example."
        let agent = AgentDefinition(
            name: "Documentation Agent", executableName: "doc-agent", mission: mission, delivery: .git,
            gitBranch: "doc-agent/project")
        var config = Configuration(agent: agent)
        config.verification = ["test -s README.md"]
        let runner = Runner(agent: agent)
        let state = root.appendingPathComponent("state")
        let records = try await runner.execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: state),
            harnesses: [DocumentationHarness(mission: mission, path: "README.md")]
        ).records
        XCTAssertEqual(records.map(\.outcome), [.committed])
        XCTAssertEqual(records.first?.branch, "doc-agent/project")
        XCTAssertEqual(
            try git(["show", "-s", "--format=%an <%ae>|%s", "doc-agent/project"]),
            "Documentation Agent <doc-agent@localhost>|doc-agent: Document the example [documentation-fixture]")
        XCTAssertEqual(try git(["status", "--porcelain"]), "")
        XCTAssertEqual(try runner.history(at: checkout, dataDirectory: state).count, 1)
        // A second run sees the accepted contents and creates no empty commit.
        let secondOutcome = try await runner.run(
            at: checkout, configuration: config, harness: DocumentationHarness(mission: mission, path: "README.md"),
            dataDirectory: state
        ).outcome
        XCTAssertEqual(secondOutcome, .noCandidate)
        // Product configuration is protected even for arbitrary agent names.
        let protectedOutcome = try await runner.run(
            at: checkout, configuration: config, harness: DocumentationHarness(mission: mission, path: "doc-agent.json"),
            dataDirectory: state
        ).outcome
        XCTAssertEqual(protectedOutcome, .rejected)
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "2")
        // The generic engine has no embedded fallback or implicit specialized mission.
        do {
            _ = try await Runner().execute(
                RunRequest(
                    directory: checkout, configuration: Configuration(), dataDirectory: root.appendingPathComponent("missing")),
                harnesses: [DocumentationHarness(mission: mission, path: "README.md")])
            XCTFail("Expected missing mission error")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("missing").path))
    }
}

extension PublicAPITests {
    func testConcurrentSessionCancellationAndEvents() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = AgentDefinition(name: "Session Test", executableName: "session-test", mission: "Write a report")
        func start(_ name: String, command: String) throws -> RunSession {
            let workspace = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            var config = Configuration(agent: agent)
            config.executor = ["fixture-sh"]
            config.tools["fixture-sh"] = ["/bin/sh", "-c", command, "{prompt}"]
            return Runner(agent: agent).start(
                RunRequest(directory: workspace, configuration: config, dataDirectory: root.appendingPathComponent("state")))
        }
        let slow = try start("slow", command: "sleep 15")
        let other = try start("other", command: "echo done > report")
        var events: [ExecutionEvent.Kind] = []
        for await event in slow.events {
            events.append(event.type)
            if event.type == .harnessStarted { slow.cancel() }
        }
        let cancelled = try await slow.result.value
        let completed = try await other.result.value
        XCTAssertEqual(events.first, .runStarted)
        XCTAssertEqual(events.last, .runFinished)
        XCTAssertEqual(cancelled.stopReason, .cancelled)
        XCTAssertEqual(cancelled.records.last?.outcome, .cancelled)
        XCTAssertEqual(completed.records.last?.outcome, .changed)
    }
}

private struct TaskHarness: HarnessAdapter, Sendable {
    let name: String
    func detect(in directory: URL) async throws {}
    func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult {
        let report = cwd.appendingPathComponent("report")
        if name == "reviewer" {
            let text = try String(contentsOf: report, encoding: .utf8)
            XCTAssertTrue(["first", "second"].contains(text))
            return CommandResult(status: 0, output: #"{"accepted":true,"reason":"Verified report"}"#, timedOut: false)
        }
        try Data(name.utf8).write(to: report)
        return CommandResult(status: 0, output: "Write report\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
    }
}

private struct StubPRProvider: PullRequestProvider {
    let url: String
    func check(repository: Workspace, timeout: TimeInterval) async throws {}
    func publish(
        repository: Workspace, branch: String, base: String, title: String, bodyFile: URL, timeout: TimeInterval
    ) async throws -> String { url }
}

extension PublicAPITests {
    func testStartPreservesCustomPullRequestProvider() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let origin = root.appendingPathComponent("origin.git")
        let checkout = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let commands = CommandRunner()
        func git(_ args: [String], at cwd: URL = checkout) throws {
            let result = try commands.run("/usr/bin/env", ["git"] + args, cwd: cwd)
            XCTAssertEqual(result.status, 0, result.output)
        }
        try git(["init", "--bare", origin.path], at: root)
        try git(["init", "-b", "main"])
        try git(["config", "user.name", "Fixture"])
        try git(["config", "user.email", "fixture@example.invalid"])
        try git(["remote", "add", "origin", origin.path])
        try Data("Initial\n".utf8).write(to: checkout.appendingPathComponent("README.md"))
        try git(["add", "."])
        try git(["commit", "-m", "Initial"])
        try git(["push", "-u", "origin", "main"])

        let mission = "Improve documentation."
        let agent = AgentDefinition(name: "Doc Agent", executableName: "doc-agent", mission: mission)
        var config = Configuration(agent: agent)
        config.workspace.delivery = .git
        config.git.action = .pr
        config.git.branch = "doc-agent/pr-test"
        config.verification = ["test -s README.md"]

        let runner = Runner(agent: agent)
        runner.pullRequestProvider = StubPRProvider(url: "https://example.com/org/repo/pull/42")
        let session = runner.start(
            RunRequest(directory: checkout, configuration: config, dataDirectory: root.appendingPathComponent("state")),
            harnesses: [DocumentationHarness(mission: mission, path: "README.md")])
        let result = try await session.result.value
        XCTAssertEqual(result.records.first?.outcome, .prOpened, result.records.first?.detail ?? "")
        XCTAssertEqual(result.records.first?.pullRequest, "https://example.com/org/repo/pull/42")
    }

    func testNativeTaskSessionRotatesExecutorsAndReviewsBeforeCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspace")
        let queue = workspace.appendingPathComponent("tasks")
        try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
        for name in ["a.md", "b.md"] { try Data("Write a report".utf8).write(to: queue.appendingPathComponent(name)) }
        var configuration = Configuration()
        configuration.tasks.enabled = true
        configuration.limits.maxIterations = 3
        configuration.verification = ["test -s report"]
        configuration.baseline = []
        let request = RunRequest(
            directory: workspace, configuration: configuration, dataDirectory: root.appendingPathComponent("state"))
        let session = Runner().start(
            request, harnesses: [TaskHarness(name: "first"), TaskHarness(name: "second")],
            reviewer: TaskHarness(name: "reviewer"))
        let result = try await session.result.value
        XCTAssertEqual(result.stopReason, .queueEmpty)
        XCTAssertEqual(result.records.map(\.harness), ["first", "second"])
        XCTAssertEqual(result.records.compactMap { $0.review?.outcome }, ["accepted", "accepted"])
        let done = try FileManager.default.contentsOfDirectory(atPath: queue.appendingPathComponent("done").path)
        XCTAssertEqual(done.sorted(), ["a.md", "b.md"])
        var lifecycle: [ExecutionEvent.Kind] = []
        for await event in session.events {
            XCTAssertEqual(event.sessionID, result.sessionID)
            if [.reviewFinished, .taskCompleted].contains(event.type) { lifecycle.append(event.type) }
        }
        XCTAssertEqual(lifecycle, [.reviewFinished, .taskCompleted, .reviewFinished, .taskCompleted])
    }

    func testStartFlowStreamsEventsStageCallbacksOutputAndSquashes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let checkout = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let commands = CommandRunner()
        func git(_ args: [String]) throws -> String {
            let result = try commands.run("/usr/bin/env", ["git"] + args, cwd: checkout)
            XCTAssertEqual(result.status, 0, result.output)
            return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try git(["init", "-b", "main"])
        _ = try git(["config", "user.name", "Fixture"])
        _ = try git(["config", "user.email", "fixture@example.invalid"])
        try Data("Initial\n".utf8).write(to: checkout.appendingPathComponent("README.md"))
        _ = try git(["add", "."])
        _ = try git(["commit", "-m", "Initial"])

        let flow = Flow(
            name: "two-stage-session", summary: "Run two stages and squash",
            stages: [
                FlowStage(name: "prepare", prompt: "Create part1", maxIterations: 1, allowIncomplete: true),
                FlowStage(name: "finish", prompt: "Create part2", completion: "Part2 created", maxIterations: 1),
            ], delivery: .git, onComplete: .squash)
        var config = Configuration()
        config.workspace.delivery = .git
        config.git.branch = "flow/session-test"
        config.git.base = "main"
        config.executor = ["fixture-sh"]
        config.tools["fixture-sh"] = [
            "/bin/sh", "-c",
            """
            if [ ! -f README.md ]; then
              echo "Squash two-stage session changes"
              exit 0
            fi
            if [ ! -f part1.txt ]; then
              echo "stage-one-output"
              echo "one" > part1.txt
              echo "Add part1"
            else
              echo "stage-two-output"
              echo "two" > part2.txt
              echo "Add part2"
              echo "SWIFT_AGENT_MISSION_COMPLETE"
            fi
            """, "{prompt}",
        ]
        config.baseline = []
        config.verification = []

        let startedStages = Mutex<[String]>([])
        let streamedOutput = Mutex("")
        let session = Runner().startFlow(
            FlowRunRequest(
                directory: checkout, flow: flow, configuration: config, dataDirectory: root.appendingPathComponent("state")),
            onStageStart: { stage, index, total in startedStages.withLock { $0.append("\(index)/\(total):\(stage.name)") } },
            onOutput: { chunk in streamedOutput.withLock { $0 += chunk } })

        var events: [ExecutionEvent.Kind] = []
        for await event in session.events { events.append(event.type) }
        let result = try await session.result.value

        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(startedStages.withLock { $0 }, ["1/2:prepare", "2/2:finish"])
        XCTAssertEqual(result.stages.map(\.name), ["prepare", "finish"])
        XCTAssertNotNil(result.squashResult)
        XCTAssertEqual(result.checkpoint?.status, .completed)
        XCTAssertEqual(events.filter { $0 == .runStarted }.count, 2)
        XCTAssertEqual(events.filter { $0 == .runFinished }.count, 2)
        XCTAssertTrue(events.contains(.squashed))
        let output = streamedOutput.withLock { $0 }
        XCTAssertTrue(output.contains("stage-one-output"))
        XCTAssertTrue(output.contains("stage-two-output"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("part1.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("part2.txt").path))
    }

    func testConcurrentFlowSessionCancellationAndEvents() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = AgentDefinition(name: "Flow Session Test", executableName: "flow-session-test")

        func startFlow(_ name: String, command: String) throws -> FlowSession {
            let workspace = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            let flow = Flow(
                name: "cancel-flow", summary: "Two stages for cancellation",
                stages: [
                    FlowStage(name: "first", prompt: "Stage one", maxIterations: 1, allowIncomplete: true),
                    FlowStage(name: "second", prompt: "Stage two", maxIterations: 1, allowIncomplete: true),
                ], delivery: .local, onComplete: .none)
            var config = Configuration(agent: agent)
            config.workspace.delivery = .local
            config.executor = ["fixture-sh"]
            config.tools["fixture-sh"] = ["/bin/sh", "-c", command, "{prompt}"]
            config.baseline = []
            config.verification = []
            return Runner(agent: agent).startFlow(
                FlowRunRequest(
                    directory: workspace, flow: flow, configuration: config, dataDirectory: root.appendingPathComponent("state")
                ))
        }

        let slow = try startFlow("slow", command: "sleep 15")
        let other = try startFlow("other", command: "if [ ! -f one.txt ]; then echo 1 > one.txt; else echo 2 > two.txt; fi")

        var slowEvents: [ExecutionEvent.Kind] = []
        for await event in slow.events {
            slowEvents.append(event.type)
            if event.type == .harnessStarted { slow.cancel() }
        }
        let cancelled = try await slow.result.value
        let completed = try await other.result.value

        XCTAssertEqual(slowEvents.first, .runStarted)
        XCTAssertEqual(slowEvents.last, .runFinished)
        XCTAssertFalse(cancelled.succeeded)
        XCTAssertEqual(cancelled.stages.map(\.name), ["first"])
        XCTAssertEqual(cancelled.stages.first?.result.stopReason, .cancelled)
        XCTAssertEqual(cancelled.stages.first?.result.records.last?.outcome, .cancelled)
        XCTAssertEqual(cancelled.checkpoint?.status, .stopped)

        XCTAssertTrue(completed.succeeded)
        XCTAssertEqual(completed.stages.map(\.name), ["first", "second"])
        XCTAssertEqual(completed.checkpoint?.status, .completed)
    }

    func testStartFlowPreservesCustomPullRequestProvider() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let origin = root.appendingPathComponent("origin.git")
        let checkout = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let commands = CommandRunner()
        func git(_ args: [String], at cwd: URL = checkout) throws {
            let result = try commands.run("/usr/bin/env", ["git"] + args, cwd: cwd)
            XCTAssertEqual(result.status, 0, result.output)
        }
        try git(["init", "--bare", origin.path], at: root)
        try git(["init", "-b", "main"])
        try git(["config", "user.name", "Fixture"])
        try git(["config", "user.email", "fixture@example.invalid"])
        try git(["remote", "add", "origin", origin.path])
        try Data("Initial\n".utf8).write(to: checkout.appendingPathComponent("README.md"))
        try git(["add", "."])
        try git(["commit", "-m", "Initial"])
        try git(["push", "-u", "origin", "main"])

        let flow = Flow(
            name: "pr-flow", summary: "Run one stage and open a PR",
            stages: [FlowStage(name: "docs", prompt: "Improve documentation.", maxIterations: 1, allowIncomplete: true)],
            delivery: .git, onComplete: .pr)
        let agent = AgentDefinition(name: "Doc Agent", executableName: "doc-agent")
        var config = Configuration(agent: agent)
        config.workspace.delivery = .git
        config.git.branch = "doc-agent/flow-pr-test"
        config.git.base = "main"
        config.baseline = []
        config.verification = ["test -s README.md"]

        let runner = Runner(agent: agent)
        runner.pullRequestProvider = StubPRProvider(url: "https://example.com/org/repo/pull/99")
        let session = runner.startFlow(
            FlowRunRequest(
                directory: checkout, flow: flow, configuration: config, dataDirectory: root.appendingPathComponent("state")),
            harnesses: [DocumentationHarness(mission: "Improve documentation.", path: "README.md")])
        var events: [ExecutionEvent.Kind] = []
        for await event in session.events { events.append(event.type) }
        let result = try await session.result.value
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.pullRequest, "https://example.com/org/repo/pull/99")
        XCTAssertEqual(result.checkpoint?.pullRequest, "https://example.com/org/repo/pull/99")
        XCTAssertTrue(events.contains(.runStarted))
        XCTAssertTrue(events.contains(.runFinished))
    }

    func testStartFlowSetupErrorPropagatesAndFinishesEventStream() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let invalidFlow = Flow(name: "empty-flow", summary: "Invalid", stages: [])
        let session = Runner().startFlow(FlowRunRequest(directory: root, flow: invalidFlow))
        var events: [ExecutionEvent] = []
        for await event in session.events { events.append(event) }
        XCTAssertTrue(events.isEmpty)
        do {
            _ = try await session.result.value
            XCTFail("Expected invalid flow error")
        } catch { XCTAssertTrue(String(describing: error).contains("at least one stage")) }
    }
}
