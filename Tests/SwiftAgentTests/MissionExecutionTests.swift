import Synchronization
import XCTest
@testable import SwiftAgentKit

private struct NamedHarness: HarnessAdapter {
    let name: String
    let action: @Sendable (String, URL) throws -> CommandResult
    func detect(in directory: URL) async throws {}
    func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult { try action(prompt, cwd) }
}

final class MissionExecutionTests: RepositoryTestCase {
    func testDiscoveryResolutionAndCriteria() async throws {
        XCTAssertThrowsError(try Missions.named("unknown"))
        XCTAssertNotNil(try Missions.named("planning").completion)
        var config = Configuration()
        XCTAssertEqual(
            try config.mission(workspace: Workspace(at: checkout), agent: .testAgent), AgentDefinition.testAgent.mission)
        config.mission.name = "translation"
        XCTAssertEqual(try config.mission(workspace: Workspace(at: checkout)), try Missions.named("translation").markdown)
        XCTAssertNotNil(try config.resolvedMission(workspace: Workspace(at: checkout)).completion)
        try write("custom.md", "Custom assignment")
        config.mission.prompt = "custom.md"
        XCTAssertEqual(try config.mission(workspace: Workspace(at: checkout), agent: .testAgent), "Custom assignment")
        XCTAssertNil(try config.resolvedMission(workspace: Workspace(at: checkout)).completion)
        config.mission.completion = "Reviewed"
        XCTAssertEqual(try config.resolvedMission(workspace: Workspace(at: checkout)).completion, "Reviewed")
        let decoded = try JSONDecoder().decode(Configuration.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded.mission.completion, "Reviewed")
    }

    func testRotationFiniteIOAndNewSessionReset() async throws {
        try FileManager.default.removeItem(at: checkout.appendingPathComponent(".git"))
        var config = Configuration()
        config.mission.name = "data-extraction"
        config.workspace.mode = .io
        config.limits.maxIterations = 5
        config.baseline = []
        config.verification = ["test -s output/records.json"]
        let calls = Mutex(0)
        let adapters = ["first", "second"].map { name in
            NamedHarness(name: name) { prompt, cwd in
                XCTAssertTrue(prompt.contains("Completion criteria:"))
                let call = calls.withLock {
                    $0 += 1
                    return $0
                }
                let output = cwd.appendingPathComponent("output/records.json")
                if call == 1 {
                    try Data("[]".utf8).write(to: output)
                    return CommandResult(status: 0, output: "Extract records", timedOut: false)
                }
                XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "[]")
                return CommandResult(status: 0, output: "Review records\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }
        }
        let runner = Runner()
        let records = try await runner.execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data), harnesses: adapters
        ).records
        XCTAssertEqual(records.map(\.harness), ["first", "second"])
        XCTAssertEqual(records.map(\.outcome), [.changed, .completed])
        XCTAssertTrue(records.last!.paths.isEmpty)
        let resumed = try await runner.execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data), harnesses: adapters
        ).records
        XCTAssertEqual(resumed.map(\.harness), ["first"])
        XCTAssertEqual(resumed.first?.outcome, .completed)
    }

    func testGitCompletionVerifiesWithoutCreatingCommit() async throws {
        var config = Configuration(agent: .testAgent)
        config.mission.completion = "Value is present"
        config.verification = ["test -s value.txt"]
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { _ in
                CommandResult(status: 0, output: "Review value\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .completed, record.detail ?? "")
        XCTAssertEqual(record.checks.count, 1)
        XCTAssertNil(record.commit)
        try assertNoCommit()
        config.verification = ["false"]
        let failed = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { _ in
                CommandResult(status: 0, output: "Review value\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertEqual(failed.outcome, .verificationFailed)
    }

    func testUnchangedCompletionRejectsConcurrentLocalEdits() async throws {
        var config = Configuration(agent: .testAgent)
        config.workspace.delivery = .local
        config.mission.completion = "Value is present"
        config.verification = []
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { _ in
                try self.write("value.txt", "Concurrent user edit")
                return CommandResult(status: 0, output: "Review value\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .rejected)
        XCTAssertTrue(record.detail?.contains("completion was not accepted") == true)
        XCTAssertEqual(
            try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "Concurrent user edit")
    }

    func testAcceptedCompletionAcrossGitDeliveryAndInputRejection() async throws {
        for delivery in [Delivery.local, .git] {
            var config = Configuration(agent: .testAgent)
            config.workspace.delivery = delivery
            config.git.branch = "main"
            config.workspace.mode = .io
            config.mission.name = "release-notes"
            config.verification = ["test -s output/release-notes.md"]
            config.baseline = []
            let record = try await Runner(agent: .testAgent).run(
                at: checkout, configuration: config,
                harness: FakeHarness { cwd in
                    try self.write("output/release-notes.md", delivery.rawValue, at: cwd)
                    return CommandResult(
                        status: 0, output: "Write release notes\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
                }, dataDirectory: data)
            XCTAssertEqual(record.outcome, .completed, record.detail ?? "")
            XCTAssertFalse(record.paths.isEmpty)
            XCTAssertEqual(record.commit != nil, delivery == .git)
            let rejected = try await Runner(agent: .testAgent).run(
                at: checkout, configuration: config,
                harness: FakeHarness { cwd in
                    try self.write("input/tampered.txt", "bad", at: cwd)
                    return CommandResult(status: 0, output: "Complete\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
                }, dataDirectory: data)
            XCTAssertFalse(rejected.succeeded)
            XCTAssertNotEqual(rejected.outcome, .completed)
            // Accept local output into the fixture before switching delivery to Git;
            // Git publication correctly refuses to overwrite untracked local artifacts.
            if delivery == .local {
                try git(["add", "output"])
                try git(["commit", "-m", "Accept local fixture output"])
            }
        }
    }

    func testContinuousIgnoresCompletionAndRotatesAfterFailure() async throws {
        try FileManager.default.removeItem(at: checkout.appendingPathComponent(".git"))
        var config = Configuration(agent: .testAgent)
        config.workspace.delivery = .local
        config.limits.maxIterations = 5
        config.limits.saturationLimit = 2
        config.verification = []
        let first = NamedHarness(name: "failure") { _, _ in CommandResult(status: 1, output: "failed", timedOut: false) }
        let second = NamedHarness(name: "continuous") { _, _ in
            CommandResult(status: 0, output: "Review\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
        }
        let records = try await Runner(agent: .testAgent).execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data), harnesses: [first, second]
        ).records
        XCTAssertEqual(records.map(\.harness), ["failure", "continuous", "failure", "continuous", "failure"])
        XCTAssertFalse(records.contains { $0.outcome == .completed })
        await assertThrowsAsync {
            try await Runner().execute(
                RunRequest(directory: checkout, configuration: config, dataDirectory: data), harnesses: [])
        }
        config.executor = []
        XCTAssertThrowsError(try config.validate())
        config.executor = ["unknown"]
        await assertThrowsAsync { try await Harnesses.selectAll(configuration: config, directory: checkout) }
    }
}
