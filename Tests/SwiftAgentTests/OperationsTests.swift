import XCTest
@testable import SwiftAgentKit

final class OperationsTests: XCTestCase {
    func testRepositoryLockRefusesSymlinksAndReleasesForReuse() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target")
        let link = root.appendingPathComponent("lock")
        try Data("preserve".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try RepositoryLock(at: link))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "preserve")
        try FileManager.default.removeItem(at: link)
        let first = try RepositoryLock(at: link)
        XCTAssertThrowsError(try RepositoryLock(at: link))
        first.release()
        let second = try RepositoryLock(at: link)
        second.release()
    }

    func testDurationValidation() throws {
        XCTAssertEqual(try ExecutionWindow.duration("4h"), 14400)
        for value in ["0h", "-1s", "nanm", "8d", "200h", "4"] { XCTAssertThrowsError(try ExecutionWindow.duration(value)) }
    }
    func testNextLocalOccurrence() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 21, hour: 5))!
        let deadline = try ExecutionWindow.until("04:00", now: now, calendar: calendar)
        XCTAssertEqual(deadline.timeIntervalSince(now), 23 * 3600)
        XCTAssertThrowsError(try ExecutionWindow.until("24:00"))
        XCTAssertThrowsError(try ExecutionWindow.until("4:00"))
    }

    func testLocalOccurrenceAcrossDaylightSavingTransitions() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))

        let springStart = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 0)))
        let springDeadline = try ExecutionWindow.until("02:30", now: springStart, calendar: calendar)
        let springExpected = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 3)))
        XCTAssertEqual(springDeadline, springExpected)

        let autumnStart = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 0)))
        let autumnDeadline = try ExecutionWindow.until("01:30", now: autumnStart, calendar: calendar)
        // The first 01:30 is 90 elapsed minutes after midnight, before clocks fall back.
        XCTAssertEqual(autumnDeadline.timeIntervalSince(autumnStart), 90 * 60)
    }

    func testDiagnoseChecksRunsBaselineAndVerification() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var config = Configuration(agent: .testAgent)
        config.baseline = ["true"]
        config.verification = ["false"]
        let results = try await Runner(agent: .testAgent).diagnoseChecks(at: root, configuration: config)
        XCTAssertEqual(results.baseline.map(\.status), [0])
        XCTAssertEqual(results.verification.map(\.status), [1])
    }

    func testDiagnoseAndDiagnoseChecksResolveGitRootFromSubdirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let nested = root.appendingPathComponent("Sources/Nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let commands = CommandRunner()
        for args in [
            ["init", "-b", "main"],
            [
                "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m",
                "Initial",
            ],
        ] { XCTAssertEqual(try commands.run("/usr/bin/env", ["git"] + args, cwd: root).status, 0) }
        try Data("ok\n".utf8).write(to: root.appendingPathComponent("marker.txt"))
        try Data("// manifest\n".utf8).write(to: root.appendingPathComponent("Package.swift"))
        let agent = AgentDefinition(
            name: "Subdir Test", executableName: "subdir-test-" + UUID().uuidString.lowercased(), mission: "Check root")
        try Data(#"{"executor":"shell","tools":{"shell":["/bin/sh","-c","true","{prompt}"]}}"#.utf8).write(
            to: root.appendingPathComponent(agent.executableName + ".json"))

        let runner = Runner(agent: agent)
        let diagnostics = try await runner.diagnose(at: nested)
        XCTAssertTrue(diagnostics.isGit)
        XCTAssertEqual(diagnostics.workspaceRoot.path, root.standardizedFileURL.resolvingSymlinksInPath().path)
        XCTAssertEqual(diagnostics.configuration.verificationCommands(at: diagnostics.workspaceRoot), ["swift test"])

        var checkConfig = diagnostics.configuration
        checkConfig.baseline = ["test -f marker.txt"]
        checkConfig.verification = ["test -f marker.txt && test -d Sources/Nested"]
        let results = try await runner.diagnoseChecks(at: nested, configuration: checkConfig)
        XCTAssertEqual(results.baseline.map(\.status), [0])
        XCTAssertEqual(results.verification.map(\.status), [0])
    }

    func testDiagnoseReportsWorkspaceAndHarnessesWhenNoMissionIsConfigured() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let agent = AgentDefinition(name: "No Mission Test", executableName: "nomission-" + UUID().uuidString.lowercased())
        let configURL = root.appendingPathComponent(agent.executableName + ".json")
        try Data(#"{"executor":"shell","tools":{"shell":["/bin/sh","-c","true","{prompt}"]},"verification":["true"]}"#.utf8)
            .write(to: configURL)

        let runner = Runner(agent: agent)
        let diagnostics = try await runner.diagnose(at: root)
        XCTAssertFalse(diagnostics.isGit)
        XCTAssertFalse(diagnostics.missionConfigured)
        XCTAssertNotNil(diagnostics.missionWarning)
        XCTAssertEqual(Set(diagnostics.workspaceConfigWarnings.map(\.setting)), ["tools", "verification"])
        XCTAssertEqual(diagnostics.harnesses, ["shell"])
        let checks = try await runner.diagnoseChecks(at: root, configuration: diagnostics.configuration)
        XCTAssertEqual(checks.verification.map(\.status), [0])

        // An explicitly configured but missing mission must still fail diagnostics.
        try Data(
            #"{"executor":"shell","tools":{"shell":["/bin/sh","-c","true","{prompt}"]},"mission":{"name":"missing-mission"}}"#
                .utf8
        ).write(to: configURL)
        do {
            _ = try await runner.diagnose(at: root)
            XCTFail("Expected diagnose to reject unknown configured mission")
        } catch {}

        // Configuring a valid mission clears the warning.
        try Data(
            #"{"executor":"shell","tools":{"shell":["/bin/sh","-c","true","{prompt}"]},"mission":{"name":"documentation"}}"#
                .utf8
        ).write(to: configURL)
        let configured = try await runner.diagnose(at: root)
        XCTAssertTrue(configured.missionConfigured)
        XCTAssertNil(configured.missionWarning)
    }
}
