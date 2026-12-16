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

        let deniedDir = temporary.appendingPathComponent("secret-creds")
        try FileManager.default.createDirectory(at: deniedDir, withIntermediateDirectories: true)
        let strictProfile = Sandbox.macOSProfile(
            workspace: checkout, allowTempDirectory: false, deniedReadPaths: [deniedDir], denyNetwork: true)
        XCTAssertTrue(strictProfile.contains("(deny file-read*"))
        XCTAssertTrue(strictProfile.contains("secret-creds"))
        XCTAssertTrue(strictProfile.contains("(deny network*)"))

        let strictLinux = Sandbox.linuxArguments(
            executable: "/bin/sh", arguments: ["-c", "true"], workspace: checkout, allowTempDirectory: true,
            deniedReadPaths: [deniedDir], denyNetwork: true)
        XCTAssertTrue(strictLinux.contains("--tmpfs"))
        XCTAssertTrue(strictLinux.contains("--unshare-net"))

        let containerArgs = Sandbox.containerArguments(
            executable: "/bin/sh", arguments: ["-c", "swift test"], workspace: checkout, image: "swift:6.1", denyNetwork: true)
        XCTAssertEqual(containerArgs.prefix(3), ["run", "--rm", "-i"])
        XCTAssertTrue(containerArgs.contains("--network"))
        XCTAssertTrue(containerArgs.contains("none"))
        XCTAssertTrue(containerArgs.contains("swift:6.1"))

        var containerConfig = Configuration()
        containerConfig.workspace.sandbox = .container
        XCTAssertThrowsError(try containerConfig.validate())
        containerConfig.workspace.sandboxImage = "swift:6.1"
        XCTAssertNoThrow(try containerConfig.validate())
        containerConfig.workspace.sandboxEnv = ["OPENAI_API_KEY"]
        XCTAssertNoThrow(try containerConfig.validate())
        containerConfig.workspace.sandboxEnv = ["BAD=VAR"]
        XCTAssertThrowsError(try containerConfig.validate())
    }

    func testContainerMountsLinkedWorktreeGitDirExtraMountsAndForwardedEnv() throws {
        let linked = temporary.appendingPathComponent("linked-wt")
        try git(["worktree", "add", "--detach", linked.path, "HEAD"])
        defer { _ = try? git(["worktree", "remove", "--force", linked.path]) }

        let extraStage = temporary.appendingPathComponent("stage-io")
        try FileManager.default.createDirectory(at: extraStage, withIntermediateDirectories: true)
        setenv("SWAG_TEST_SANDBOX_KEY", "secret-val", 1)
        defer { unsetenv("SWAG_TEST_SANDBOX_KEY") }

        let args = Sandbox.containerArguments(
            executable: "/bin/sh", arguments: ["-c", "git status"], workspace: linked, image: "swift:6.1",
            extraMounts: [(extraStage, "/swag-io")], forwardedEnv: ["SWAG_TEST_SANDBOX_KEY", "SWAG_UNSET_KEY"])
        let commonGit = checkout.appendingPathComponent(".git").standardizedFileURL.resolvingSymlinksInPath().path
        XCTAssertTrue(args.contains("\(commonGit):\(commonGit)"), "Expected linked worktree common .git mount in \(args)")
        let stageResolved = extraStage.standardizedFileURL.resolvingSymlinksInPath().path
        XCTAssertTrue(args.contains("\(stageResolved):/swag-io"))
        XCTAssertTrue(args.contains("SWAG_TEST_SANDBOX_KEY"))
        XCTAssertFalse(args.contains("secret-val"))
        XCTAssertFalse(args.contains("SWAG_UNSET_KEY"))
        XCTAssertTrue(Sandbox.defaultDeniedHomeEntries.contains(".config/gcloud"))
        XCTAssertTrue(Sandbox.defaultDeniedHomeEntries.contains(".docker/config.json"))
    }

    func testSandboxOffReturnsUnmodifiedCommand() throws {
        let wrapped = try Sandbox.wrap(executable: "/bin/sh", arguments: ["-c", "echo hi"], mode: .off, workspace: checkout)
        XCTAssertEqual(wrapped.executable, "/bin/sh")
        XCTAssertEqual(wrapped.arguments, ["-c", "echo hi"])
    }

    func testWorkspaceToolsRunCommandDescriptionReflectsSandboxMode() {
        let tools = WorkspaceTools(root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 60)
        func runCommandDescription() -> String? { tools.schemas.first { $0.name == "run_command" }?.description }
        let unsandboxed = ExecutionContext.$sandboxMode.withValue(.off) { runCommandDescription() }
        XCTAssertTrue(unsandboxed?.contains("No filesystem sandbox") == true)
        let sandboxed = ExecutionContext.$sandboxMode.withValue(.workspace) { runCommandDescription() }
        XCTAssertTrue(sandboxed?.contains("confined by the active OS sandbox") == true)
        XCTAssertFalse(sandboxed?.contains("No filesystem sandbox") == true)
        let strict = ExecutionContext.$sandboxMode.withValue(.strict) { runCommandDescription() }
        XCTAssertTrue(strict?.contains("strict OS sandbox") == true)
        let container = ExecutionContext.$sandboxMode.withValue(.container) { runCommandDescription() }
        XCTAssertTrue(container?.contains("container sandbox") == true)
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

            let secretDir = temporary.appendingPathComponent("denied-read")
            try FileManager.default.createDirectory(at: secretDir, withIntermediateDirectories: true)
            let secretFile = secretDir.appendingPathComponent("id_rsa")
            try Data("top-secret".utf8).write(to: secretFile)
            let strictWrapped = try Sandbox.wrap(
                executable: "/bin/sh", arguments: ["-c", "cat '\(secretFile.path)'"], mode: .strict, workspace: checkout,
                allowTempDirectory: false, deniedReadPaths: [secretDir], denyNetwork: true)
            let strictResult = try CommandRunner().run(strictWrapped.executable, strictWrapped.arguments, cwd: checkout)
            XCTAssertNotEqual(strictResult.status, 0)
            XCTAssertFalse(strictResult.output.contains("top-secret"))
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
