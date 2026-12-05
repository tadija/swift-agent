import XCTest
@testable import SwiftAgentKit

private struct NamedHarness: HarnessAdapter {
    let name: String
    let action: (String, URL) throws -> CommandResult
    func detect(in directory: URL) throws {}
    func run(prompt: String, cwd: URL, timeout: TimeInterval) throws -> CommandResult { try action(prompt, cwd) }
}

final class MissionExecutionTests: RepositoryTestCase {
    func testDiscoveryResolutionAndCriteria() throws {
        XCTAssertEqual(Set(Missions.all.map(\.name)).count, 7)
        XCTAssertThrowsError(try Missions.named("unknown"))
        XCTAssertNotNil(try Missions.named("planning").completionCriteria)
        XCTAssertThrowsError(try Missions.named("task-planning"))
        var config = Configuration()
        XCTAssertEqual(
            try config.mission(workspace: Workspace(at: checkout), agent: .testAgent), AgentDefinition.testAgent.mission)
        config.missionName = "translation"
        XCTAssertEqual(try config.mission(workspace: Workspace(at: checkout)), try Missions.named("translation").markdown)
        XCTAssertNotNil(try config.resolvedMission(workspace: Workspace(at: checkout)).completionCriteria)
        try write("custom.md", "Custom assignment")
        config.prompt = "custom.md"
        XCTAssertEqual(try config.mission(workspace: Workspace(at: checkout), agent: .testAgent), "Custom assignment")
        XCTAssertNil(try config.resolvedMission(workspace: Workspace(at: checkout)).completionCriteria)
        config.completionCriteria = "Reviewed"
        XCTAssertEqual(try config.resolvedMission(workspace: Workspace(at: checkout)).completionCriteria, "Reviewed")
        let decoded = try JSONDecoder().decode(Configuration.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded.completionCriteria, "Reviewed")
    }

    func testRotationFiniteIOAndNewSessionReset() throws {
        try FileManager.default.removeItem(at: checkout.appendingPathComponent(".git"))
        var config = Configuration()
        config.missionName = "data-extraction"
        config.mode = .io
        config.maxIterations = 5
        config.baseline = []
        config.verification = ["test -s output/records.json"]
        var calls = 0
        let adapters = ["first", "second"].map { name in
            NamedHarness(name: name) { prompt, cwd in
                XCTAssertTrue(prompt.contains("Completion criteria:"))
                calls += 1
                let output = cwd.appendingPathComponent("output/records.json")
                if calls == 1 {
                    try Data("[]".utf8).write(to: output)
                    return CommandResult(status: 0, output: "Extract records", timedOut: false)
                }
                XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "[]")
                return CommandResult(status: 0, output: "Review records\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }
        }
        let runner = Runner()
        let records = try runner.execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: adapters).records
        XCTAssertEqual(records.map(\.harness), ["first", "second"])
        XCTAssertEqual(records.map(\.outcome), ["changed", "completed"])
        XCTAssertTrue(records.last!.paths.isEmpty)
        let resumed = try runner.execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: adapters).records
        XCTAssertEqual(resumed.map(\.harness), ["first"])
        XCTAssertEqual(resumed.first?.outcome, "completed")
    }

    func testGitCompletionVerifiesWithoutCreatingCommit() throws {
        var config = Configuration(agent: .testAgent)
        config.completionCriteria = "Value is present"
        config.verification = ["test -s value.txt"]
        let record = try Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { _ in
                CommandResult(status: 0, output: "Review value\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, "completed", record.detail ?? "")
        XCTAssertEqual(record.checks.count, 1)
        XCTAssertNil(record.commit)
        try assertNoCommit()
        config.verification = ["false"]
        let failed = try Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { _ in
                CommandResult(status: 0, output: "Review value\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertEqual(failed.outcome, "verification_failed")
    }

    func testUnchangedCompletionRejectsConcurrentLocalEdits() throws {
        var config = Configuration(agent: .testAgent)
        config.delivery = .local
        config.completionCriteria = "Value is present"
        config.verification = []
        let record = try Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { _ in
                try self.write("value.txt", "Concurrent user edit")
                return CommandResult(status: 0, output: "Review value\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, "rejected")
        XCTAssertTrue(record.detail?.contains("completion was not accepted") == true)
        XCTAssertEqual(
            try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "Concurrent user edit")
    }

    func testAcceptedCompletionAcrossGitDeliveryAndInputRejection() throws {
        for delivery in [Delivery.local, .git] {
            var config = Configuration(agent: .testAgent)
            config.delivery = delivery
            config.gitBranch = "main"
            config.mode = .io
            config.missionName = "release-notes"
            config.verification = ["test -s output/release-notes.md"]
            config.baseline = []
            let record = try Runner(agent: .testAgent).run(
                at: checkout, configuration: config,
                harness: FakeHarness { cwd in
                    try self.write("output/release-notes.md", delivery.rawValue, at: cwd)
                    return CommandResult(
                        status: 0, output: "Write release notes\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
                }, dataDirectory: data)
            XCTAssertEqual(record.outcome, "completed", record.detail ?? "")
            XCTAssertFalse(record.paths.isEmpty)
            XCTAssertEqual(record.commit != nil, delivery == .git)
            let rejected = try Runner(agent: .testAgent).run(
                at: checkout, configuration: config,
                harness: FakeHarness { cwd in
                    try self.write("input/tampered.txt", "bad", at: cwd)
                    return CommandResult(status: 0, output: "Complete\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
                }, dataDirectory: data)
            XCTAssertFalse(rejected.succeeded)
            XCTAssertNotEqual(rejected.outcome, "completed")
            // Accept local output into the fixture before switching delivery to Git;
            // Git publication correctly refuses to overwrite untracked local artifacts.
            if delivery == .local {
                try git(["add", "output"])
                try git(["commit", "-m", "Accept local fixture output"])
            }
        }
    }

    func testContinuousIgnoresCompletionAndRotatesAfterFailure() throws {
        try FileManager.default.removeItem(at: checkout.appendingPathComponent(".git"))
        var config = Configuration(agent: .testAgent)
        config.delivery = .local
        config.maxIterations = 5
        config.saturationLimit = 2
        config.verification = []
        let first = NamedHarness(name: "failure") { _, _ in CommandResult(status: 1, output: "failed", timedOut: false) }
        let second = NamedHarness(name: "continuous") { _, _ in
            CommandResult(status: 0, output: "Review\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
        }
        let records = try Runner(agent: .testAgent).execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: [first, second]).records
        XCTAssertEqual(records.map(\.harness), ["failure", "continuous", "failure", "continuous", "failure"])
        XCTAssertFalse(records.contains { $0.outcome == "completed" })
        XCTAssertThrowsError(try Runner().execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: []))
        config.harnesses = []
        XCTAssertThrowsError(try config.validate())
        config.harnesses = ["unknown"]
        XCTAssertThrowsError(try Harnesses.selectAll(configuration: config, directory: checkout))
    }
}
