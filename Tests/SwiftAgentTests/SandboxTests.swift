import XCTest
@testable import SwiftAgentKit

final class SandboxTests: RepositoryTestCase {
    func testSandboxConfigurationDefaultsAndRoundTrip() throws {
        XCTAssertEqual(Configuration().workspace.sandbox, .off)
        let decoded = try JSONDecoder().decode(Configuration.self, from: Data(#"{"workspace":{"sandbox":"workspace"}}"#.utf8))
        XCTAssertEqual(decoded.workspace.sandbox, .workspace)
        let roundTrip = try JSONDecoder().decode(Configuration.self, from: JSONEncoder().encode(decoded))
        XCTAssertEqual(roundTrip.workspace.sandbox, .workspace)
        XCTAssertThrowsError(
            try JSONDecoder().decode(Configuration.self, from: Data(#"{"workspace":{"sandbox":"invalid"}}"#.utf8)))
    }

    func testSandboxProfileAndLinuxArgumentsFormatting() throws {
        let workspace = temporary.appendingPathComponent("ws \"quoted\"")
        let profile = Sandbox.macOSProfile(workspace: workspace, allowTempDirectory: false)
        XCTAssertTrue(profile.contains("(deny file-write*)"))
        XCTAssertTrue(profile.contains("ws \\\"quoted\\\""))

        let linux = Sandbox.linuxArguments(
            executable: "/bin/sh", arguments: ["-c", "true"], workspace: checkout, allowTempDirectory: true)
        XCTAssertTrue(linux.contains("--ro-bind"))
        XCTAssertTrue(linux.contains("--die-with-parent"))
        XCTAssertEqual(linux.suffix(4), ["--", "/bin/sh", "-c", "true"])
    }

    func testSandboxOffReturnsUnmodifiedCommand() throws {
        let wrapped = try Sandbox.wrap(executable: "/bin/sh", arguments: ["-c", "echo hi"], mode: .off, workspace: checkout)
        XCTAssertEqual(wrapped.executable, "/bin/sh")
        XCTAssertEqual(wrapped.arguments, ["-c", "echo hi"])
    }

    #if os(macOS)
        func testMacOSWorkspaceSandboxAllowsInsideAndBlocksOutsideWrites() throws {
            let outsideDir = temporary.appendingPathComponent("outside-dir")
            try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
            let insideFile = checkout.appendingPathComponent("sandbox-ok.txt")
            let outsideFile = outsideDir.appendingPathComponent("sandbox-blocked.txt")

            let allowWrapped = try Sandbox.wrap(
                executable: "/bin/sh", arguments: ["-c", "printf ok > '\(insideFile.path)'"], mode: .workspace,
                workspace: checkout, allowTempDirectory: false)
            let allowResult = try CommandRunner().run(allowWrapped.executable, allowWrapped.arguments, cwd: checkout)
            XCTAssertEqual(allowResult.status, 0, allowResult.output)
            XCTAssertEqual(try String(contentsOf: insideFile, encoding: .utf8), "ok")

            let blockWrapped = try Sandbox.wrap(
                executable: "/bin/sh", arguments: ["-c", "printf bad > '\(outsideFile.path)'"], mode: .workspace,
                workspace: checkout, allowTempDirectory: false)
            let blockResult = try CommandRunner().run(blockWrapped.executable, blockWrapped.arguments, cwd: checkout)
            XCTAssertNotEqual(blockResult.status, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: outsideFile.path))
        }

        func testRunnerAppliesWorkspaceSandboxToChecks() async throws {
            var config = Configuration(agent: .testAgent)
            config.workspace.sandbox = .workspace
            config.verification = ["test -s value.txt"]
            let record = try await Runner(agent: .testAgent).run(
                at: checkout, configuration: config,
                harness: FakeHarness { cwd in
                    try self.write("value.txt", "after\n", at: cwd)
                    return self.success()
                }, dataDirectory: data)
            XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        }
    #endif
}
