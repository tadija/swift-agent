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
            executable: "/bin/sh", arguments: ["-c", "swift test"], workspace: checkout, image: "swift:6.1", denyNetwork: true,
            memory: "4g", cpus: "2")
        XCTAssertEqual(containerArgs.prefix(3), ["run", "--rm", "-i"])
        XCTAssertTrue(containerArgs.contains("--cap-drop=ALL"))
        XCTAssertTrue(containerArgs.contains("--security-opt=no-new-privileges"))
        XCTAssertTrue(containerArgs.contains("--read-only"))
        if let tmpfsIndex = containerArgs.firstIndex(of: "--tmpfs") {
            XCTAssertEqual(containerArgs[tmpfsIndex + 1], "/tmp")
        } else {
            XCTFail("Expected --tmpfs /tmp in \(containerArgs)")
        }
        XCTAssertTrue(containerArgs.contains("--pids-limit"))
        XCTAssertTrue(containerArgs.contains("256"))
        XCTAssertTrue(containerArgs.contains("--memory"))
        XCTAssertTrue(containerArgs.contains("4g"))
        XCTAssertTrue(containerArgs.contains("--cpus"))
        XCTAssertTrue(containerArgs.contains("2"))
        XCTAssertTrue(containerArgs.contains("--network"))
        XCTAssertTrue(containerArgs.contains("none"))
        XCTAssertTrue(containerArgs.contains("swift:6.1"))

        XCTAssertNil(Sandbox.containerUser(forUID: 0, gid: 0))
        XCTAssertEqual(Sandbox.containerUser(forUID: 1000, gid: 1000), "1000:1000")
        let explicitUserArgs = Sandbox.containerArguments(
            executable: "/bin/sh", arguments: ["-c", "true"], workspace: checkout, image: "swift:6.1", user: "1000:1000")
        if let userIndex = explicitUserArgs.firstIndex(of: "--user") {
            XCTAssertEqual(explicitUserArgs[userIndex + 1], "1000:1000")
        } else {
            XCTFail("Expected --user 1000:1000 in \(explicitUserArgs)")
        }
        let noUserArgs = Sandbox.containerArguments(
            executable: "/bin/sh", arguments: ["-c", "true"], workspace: checkout, image: "swift:6.1", user: nil)
        XCTAssertFalse(noUserArgs.contains("--user"))
        #if os(Linux)
            if getuid() != 0 { XCTAssertTrue(containerArgs.contains("--user")) }
        #else
            XCTAssertFalse(containerArgs.contains("--user"))
        #endif

        let extraWritable = temporary.appendingPathComponent("bwrap-writable")
        let extraReadable = temporary.appendingPathComponent("bwrap-readable")
        try FileManager.default.createDirectory(at: extraWritable, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: extraReadable, withIntermediateDirectories: true)
        let isolatedLinux = Sandbox.linuxArguments(
            executable: "/bin/sh", arguments: ["-c", "true"], workspace: checkout, extraWritablePaths: [extraWritable],
            extraReadablePaths: [extraReadable], allowTempDirectory: true)
        let resolvedWorkspace = checkout.standardizedFileURL.resolvingSymlinksInPath().path
        let resolvedWritable = extraWritable.standardizedFileURL.resolvingSymlinksInPath().path
        let resolvedReadable = extraReadable.standardizedFileURL.resolvingSymlinksInPath().path
        XCTAssertFalse(
            zip(isolatedLinux, isolatedLinux.dropFirst()).contains { $0 == "--bind" && $1 == "/tmp" },
            "Host /tmp must not be bind-mounted in bwrap: \(isolatedLinux)")
        let tmpfsIdx = try XCTUnwrap(isolatedLinux.firstIndex(of: "--tmpfs"))
        XCTAssertEqual(isolatedLinux[tmpfsIdx + 1], "/tmp")
        let setenvIdx = try XCTUnwrap(isolatedLinux.firstIndex(of: "--setenv"))
        XCTAssertEqual(Array(isolatedLinux[setenvIdx..<(setenvIdx + 3)]), ["--setenv", "TMPDIR", "/tmp"])
        let wsBindIdx = try XCTUnwrap(isolatedLinux.firstIndex(of: resolvedWorkspace))
        XCTAssertLessThan(tmpfsIdx, wsBindIdx, "--tmpfs /tmp must precede workspace bind mount")
        let writableIdx = try XCTUnwrap(isolatedLinux.firstIndex(of: resolvedWritable))
        XCTAssertEqual(isolatedLinux[writableIdx - 1], "--bind")
        let readableIdx = try XCTUnwrap(isolatedLinux.firstIndex(of: resolvedReadable))
        XCTAssertEqual(isolatedLinux[readableIdx - 1], "--ro-bind")

        let noTempLinux = Sandbox.linuxArguments(
            executable: "/bin/sh", arguments: ["-c", "true"], workspace: checkout, allowTempDirectory: false)
        XCTAssertFalse(noTempLinux.contains("--tmpfs"))
        XCTAssertFalse(noTempLinux.contains("--setenv"))
        XCTAssertFalse(zip(noTempLinux, noTempLinux.dropFirst()).contains { $0 == "--bind" && $1 == "/tmp" })

        var containerConfig = Configuration()
        containerConfig.workspace.sandbox = .container
        XCTAssertThrowsError(try containerConfig.validate())
        containerConfig.workspace.sandboxImage = "swift:6.1"
        XCTAssertNoThrow(try containerConfig.validate())
        containerConfig.workspace.sandboxEnv = ["OPENAI_API_KEY"]
        XCTAssertNoThrow(try containerConfig.validate())
        containerConfig.workspace.sandboxEnv = ["BAD=VAR"]
        XCTAssertThrowsError(try containerConfig.validate())
        containerConfig.workspace.sandboxEnv = []
        containerConfig.workspace.sandboxWritablePaths = ["~/.cache", "/tmp/swag-extra"]
        XCTAssertNoThrow(try containerConfig.validate())
        containerConfig.workspace.sandboxWritablePaths = ["relative/path"]
        XCTAssertThrowsError(try containerConfig.validate())
        containerConfig.workspace.sandboxWritablePaths = []
        containerConfig.workspace.sandboxMemory = "4g"
        containerConfig.workspace.sandboxCPUs = "1.5"
        XCTAssertNoThrow(try containerConfig.validate())
        containerConfig.workspace.sandboxMemory = "bad-mem"
        XCTAssertThrowsError(try containerConfig.validate())
        containerConfig.workspace.sandboxMemory = "4g"
        containerConfig.workspace.sandboxCPUs = "0"
        XCTAssertThrowsError(try containerConfig.validate())

        let home = URL(fileURLWithPath: "/Users/example")
        let resolved = Sandbox.resolveWritablePaths(["~/.cache/swiftpm", "/var/tmp/tool"], home: home)
        XCTAssertEqual(resolved.map(\.path), ["/Users/example/.cache/swiftpm", "/var/tmp/tool"])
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
        XCTAssertTrue(args.contains("\(commonGit):\(commonGit):ro"), "Expected read-only linked worktree .git mount in \(args)")
        XCTAssertFalse(args.contains("\(commonGit):\(commonGit)"))
        let stageResolved = extraStage.standardizedFileURL.resolvingSymlinksInPath().path
        XCTAssertTrue(args.contains("\(stageResolved):/swag-io"))
        XCTAssertTrue(args.contains("SWAG_TEST_SANDBOX_KEY"))
        XCTAssertFalse(args.contains("secret-val"))
        XCTAssertFalse(args.contains("SWAG_UNSET_KEY"))
        XCTAssertTrue(Sandbox.defaultDeniedHomeEntries.contains(".config/gcloud"))
        XCTAssertTrue(Sandbox.defaultDeniedHomeEntries.contains(".docker/config.json"))
        XCTAssertTrue(Sandbox.defaultDeniedHomeEntries.contains(".git-credentials"))
        XCTAssertTrue(Sandbox.defaultDeniedHomeEntries.contains("Library/Keychains"))
    }

    func testSandboxWritablePathsDenylistValidationAndResolution() throws {
        let fakeHome = temporary.appendingPathComponent("fake-home")
        try FileManager.default.createDirectory(at: fakeHome.appendingPathComponent(".ssh"), withIntermediateDirectories: true)

        let denied =
            [
                "/", "///", "/tmp/..", "~", "~/", "~/.", "~/cache/..", "~/..", fakeHome.path, fakeHome.path + "/",
                fakeHome.deletingLastPathComponent().path, "~/.cache/../.ssh", "~/.ssh/authorized_keys", "~/.aws/credentials",
                "~/.config", "~/.docker", "~/Library", "~/Library/Keychains/login.keychain-db", "/tmp/bad\npath",
                "relative/path",
            ] + Sandbox.defaultDeniedHomeEntries.map { "~/\($0)" }

        for entry in denied {
            XCTAssertThrowsError(
                try Sandbox.validateWritablePath(entry, home: fakeHome), "Expected denied writable path to fail: \(entry)")
        }

        #if os(macOS)
            for entry in ["~/.SSH", "~/library/keychains", "~/LIBRARY/Keychains/login.keychain-db", "~/library"] {
                XCTAssertThrowsError(
                    try Sandbox.validateWritablePath(entry, home: fakeHome),
                    "Expected case-insensitive macOS denied path to fail: \(entry)")
            }
        #endif

        let symlinkToSSH = temporary.appendingPathComponent("link-to-ssh")
        try FileManager.default.createSymbolicLink(
            at: symlinkToSSH, withDestinationURL: fakeHome.appendingPathComponent(".ssh"))
        XCTAssertThrowsError(try Sandbox.validateWritablePath(symlinkToSSH.path, home: fakeHome))

        let symlinkToHome = temporary.appendingPathComponent("link-to-home")
        try FileManager.default.createSymbolicLink(at: symlinkToHome, withDestinationURL: fakeHome)
        XCTAssertThrowsError(try Sandbox.validateWritablePath(symlinkToHome.path, home: fakeHome))
        XCTAssertThrowsError(
            try Sandbox.validateWritablePath(symlinkToHome.appendingPathComponent(".git-credentials").path, home: fakeHome))

        let danglingLinkToKeychains = temporary.appendingPathComponent("dangling-keychains")
        try FileManager.default.createSymbolicLink(
            at: danglingLinkToKeychains, withDestinationURL: fakeHome.appendingPathComponent("Library/Keychains"))
        XCTAssertThrowsError(try Sandbox.validateWritablePath(danglingLinkToKeychains.path, home: fakeHome))

        let allowed = [
            "~/.cache", "~/.cache/swiftpm", "~/.cargo", "~/.config/swiftpm", "~/Library/Caches", "~/.ssh-cache",
            "/tmp/swag-extra",
        ]
        for entry in allowed {
            XCTAssertNoThrow(
                try Sandbox.validateWritablePath(entry, home: fakeHome), "Expected allowed writable path to pass: \(entry)")
        }

        let resolved = Sandbox.resolveWritablePaths(
            ["/", "~/.ssh", "~/.git-credentials", "~/Library/Keychains", "~/.cache/swiftpm", "/var/tmp/tool"], home: fakeHome)
        XCTAssertEqual(
            resolved.map(\.path), [fakeHome.appendingPathComponent(".cache/swiftpm").standardizedFileURL.path, "/var/tmp/tool"])

        var config = Configuration()
        for entry in ["/", "~/", "~/.ssh", "~/.git-credentials", "~/Library/Keychains", "~/.config"] {
            config.workspace.sandboxWritablePaths = [entry]
            XCTAssertThrowsError(try config.validate(), "Expected Configuration.validate() to reject: \(entry)")
        }
        config.workspace.sandboxWritablePaths = ["~/.cache/swiftpm", "~/Library/Caches"]
        XCTAssertNoThrow(try config.validate())

        #if os(macOS)
            XCTAssertThrowsError(
                try ExecutionContext.$sandboxWritablePaths.withValue(["~/.ssh"]) {
                    try Sandbox.wrap(executable: "/bin/sh", arguments: ["-c", "true"], mode: .workspace, workspace: checkout)
                })
            XCTAssertThrowsError(
                try ExecutionContext.$sandboxWritablePaths.withValue(["/"]) {
                    try Sandbox.wrap(executable: "/bin/sh", arguments: ["-c", "true"], mode: .strict, workspace: checkout)
                })
        #endif
    }

    func testSandboxOffReturnsUnmodifiedCommand() throws {
        let wrapped = try Sandbox.wrap(executable: "/bin/sh", arguments: ["-c", "echo hi"], mode: .off, workspace: checkout)
        XCTAssertEqual(wrapped.executable, "/bin/sh")
        XCTAssertEqual(wrapped.arguments, ["-c", "echo hi"])
    }

    func testSensitiveEnvironmentScrubbingRespectsAllowlist() async throws {
        let sample = [
            "PATH": "/usr/bin", "HOME": "/Users/test", "OPENAI_API_KEY": "sk-secret", "ANTHROPIC_API_KEY": "sk-ant-secret",
            "AWS_SECRET_ACCESS_KEY": "aws-secret", "GH_TOKEN": "ghp-secret", "CUSTOM_API_TOKEN": "tok", "SAFE_FLAG": "1",
        ]
        let scrubbed = Sandbox.scrubbedEnvironment(from: sample, allowlist: ["OPENAI_API_KEY"])
        XCTAssertEqual(scrubbed["PATH"], "/usr/bin")
        XCTAssertEqual(scrubbed["SAFE_FLAG"], "1")
        XCTAssertEqual(scrubbed["OPENAI_API_KEY"], "sk-secret")
        XCTAssertNil(scrubbed["ANTHROPIC_API_KEY"])
        XCTAssertNil(scrubbed["AWS_SECRET_ACCESS_KEY"])
        XCTAssertNil(scrubbed["GH_TOKEN"])
        XCTAssertNil(scrubbed["CUSTOM_API_TOKEN"])

        setenv("SWAG_TEST_API_KEY", "secret-1", 1)
        setenv("SWAG_ALLOWED_TOKEN", "allowed-2", 1)
        defer {
            unsetenv("SWAG_TEST_API_KEY")
            unsetenv("SWAG_ALLOWED_TOKEN")
        }
        let result = try await ExecutionContext.$sandboxEnv.withValue(["SWAG_ALLOWED_TOKEN"]) {
            try await CommandRunner().runAsync(
                "/bin/sh", ["-c", "printf '%s|%s' \"$SWAG_TEST_API_KEY\" \"$SWAG_ALLOWED_TOKEN\""], cwd: checkout,
                scrubSensitiveEnvironment: true)
        }
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout, "|allowed-2")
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

        func testDiagnoseChecksAppliesSandboxAndScrubsSensitiveEnvironment() async throws {
            setenv("SWAG_DIAGNOSE_SECRET_API_KEY", "secret-val", 1)
            setenv("SWAG_DIAGNOSE_ALLOWED_TOKEN", "allowed-val", 1)
            defer {
                unsetenv("SWAG_DIAGNOSE_SECRET_API_KEY")
                unsetenv("SWAG_DIAGNOSE_ALLOWED_TOKEN")
            }

            let runner = Runner(agent: .testAgent)
            let envProbe = #"printf '%s|%s' "$SWAG_DIAGNOSE_SECRET_API_KEY" "$SWAG_DIAGNOSE_ALLOWED_TOKEN""#

            var unsandboxed = Configuration(agent: .testAgent)
            unsandboxed.workspace.sandbox = .off
            unsandboxed.baseline = [envProbe]
            unsandboxed.verification = [envProbe]
            let offResults = try await runner.diagnoseChecks(at: checkout, configuration: unsandboxed)
            XCTAssertEqual(offResults.baseline.first?.status, 0)
            XCTAssertEqual(offResults.baseline.first?.output, "secret-val|allowed-val")

            var workspaceConfig = Configuration(agent: .testAgent)
            workspaceConfig.workspace.sandbox = .workspace
            workspaceConfig.workspace.sandboxEnv = ["SWAG_DIAGNOSE_ALLOWED_TOKEN"]
            workspaceConfig.baseline = [envProbe]
            workspaceConfig.verification = ["test -s value.txt"]
            let wsResults = try await runner.diagnoseChecks(at: checkout, configuration: workspaceConfig)
            XCTAssertEqual(wsResults.baseline.first?.status, 0, wsResults.baseline.first?.output ?? "")
            XCTAssertEqual(wsResults.baseline.first?.output, "|allowed-val")
            XCTAssertEqual(wsResults.verification.first?.status, 0, wsResults.verification.first?.output ?? "")

            var strictConfig = Configuration(agent: .testAgent)
            strictConfig.workspace.sandbox = .strict
            strictConfig.workspace.sandboxEnv = ["SWAG_DIAGNOSE_ALLOWED_TOKEN"]
            let socketProbe =
                #"/usr/bin/perl -MIO::Socket::INET -e 'IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => 0, Proto => "tcp", Listen => 1) or exit 1'"#
            strictConfig.baseline = [envProbe]
            strictConfig.verification = [socketProbe]
            let strictResults = try await runner.diagnoseChecks(at: checkout, configuration: strictConfig)
            XCTAssertEqual(strictResults.baseline.first?.status, 0, strictResults.baseline.first?.output ?? "")
            XCTAssertEqual(strictResults.baseline.first?.output, "|allowed-val")
            XCTAssertNotEqual(
                strictResults.verification.first?.status, 0, "Expected strict sandbox to block network in diagnoseChecks")
        }
    #endif

    #if os(Linux)
        private func isLinuxBwrapRuntimeAvailable() -> Bool {
            guard let bwrap = Sandbox.findExecutable(named: "bwrap") else { return false }
            let probe = try? CommandRunner().run(
                bwrap,
                ["--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--unshare-net", "--", "/bin/sh", "-c", "true"],
                cwd: checkout)
            return probe?.status == 0
        }

        /// Skips (never silently passes) when bwrap cannot run; `SWAG_REQUIRE_BWRAP_TESTS=1` turns the skip into a failure.
        private func requireLinuxBwrapRuntime() throws {
            guard !isLinuxBwrapRuntimeAvailable() else { return }
            let reason = "bubblewrap (bwrap) is not installed or cannot create namespaces on this host"
            if ProcessInfo.processInfo.environment["SWAG_REQUIRE_BWRAP_TESTS"] == "1" {
                XCTFail(reason + " (SWAG_REQUIRE_BWRAP_TESTS=1)")
                throw AgentError.message(reason)
            }
            throw XCTSkip(reason)
        }

        func testLinuxBwrapWorkspaceAndStrictSandboxConfinement() throws {
            if Sandbox.findExecutable(named: "bwrap") == nil {
                XCTAssertFalse(Sandbox.isLocalSandboxAvailable)
                XCTAssertThrowsError(
                    try Sandbox.wrap(executable: "/bin/sh", arguments: ["-c", "true"], mode: .workspace, workspace: checkout)
                ) { error in XCTAssertTrue(String(describing: error).contains("bubblewrap (bwrap)"), String(describing: error))
                }
            }
            try requireLinuxBwrapRuntime()

            let outsideDir = temporary.appendingPathComponent("outside-dir")
            try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
            let extraWritable = temporary.appendingPathComponent("extra-writable")
            try FileManager.default.createDirectory(at: extraWritable, withIntermediateDirectories: true)
            let insideFile = checkout.appendingPathComponent("sandbox-ok.txt")
            let extraFile = extraWritable.appendingPathComponent("extra-ok.txt")
            let outsideFile = outsideDir.appendingPathComponent("sandbox-blocked.txt")

            let allowWrapped = try Sandbox.wrap(
                executable: "/bin/sh", arguments: ["-c", "printf ok > '\(insideFile.path)'"], mode: .workspace,
                workspace: checkout, allowTempDirectory: false)
            let allowResult = try CommandRunner().run(allowWrapped.executable, allowWrapped.arguments, cwd: checkout)
            XCTAssertEqual(allowResult.status, 0, allowResult.output)
            XCTAssertEqual(try String(contentsOf: insideFile, encoding: .utf8), "ok")

            let extraWrapped = try Sandbox.wrap(
                executable: "/bin/sh", arguments: ["-c", "printf extra-ok > '\(extraFile.path)'"], mode: .workspace,
                workspace: checkout, extraWritablePaths: [extraWritable], allowTempDirectory: false)
            let extraResult = try CommandRunner().run(extraWrapped.executable, extraWrapped.arguments, cwd: checkout)
            XCTAssertEqual(extraResult.status, 0, extraResult.output)
            XCTAssertEqual(try String(contentsOf: extraFile, encoding: .utf8), "extra-ok")

            let blockWrapped = try Sandbox.wrap(
                executable: "/bin/sh", arguments: ["-c", "printf bad > '\(outsideFile.path)'"], mode: .workspace,
                workspace: checkout, allowTempDirectory: false)
            let blockResult = try CommandRunner().run(blockWrapped.executable, blockWrapped.arguments, cwd: checkout)
            XCTAssertNotEqual(blockResult.status, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: outsideFile.path))

            let tmpProbeName = "swag-bwrap-tmp-\(UUID().uuidString)"
            let hostTmpProbe = URL(fileURLWithPath: "/tmp").appendingPathComponent(tmpProbeName)
            defer { try? FileManager.default.removeItem(at: hostTmpProbe) }
            let tmpWrapped = try Sandbox.wrap(
                executable: "/bin/sh",
                arguments: ["-c", #"test "$TMPDIR" = /tmp && printf isolated > "/tmp/\#(tmpProbeName)""#], mode: .workspace,
                workspace: checkout, allowTempDirectory: true)
            let tmpResult = try CommandRunner().run(tmpWrapped.executable, tmpWrapped.arguments, cwd: checkout)
            XCTAssertEqual(tmpResult.status, 0, tmpResult.output)
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: hostTmpProbe.path),
                "bwrap private --tmpfs /tmp must not write to host /tmp")

            let secretDir = temporary.appendingPathComponent("denied-read")
            try FileManager.default.createDirectory(at: secretDir, withIntermediateDirectories: true)
            let secretDirFile = secretDir.appendingPathComponent("id_rsa")
            try Data("top-secret".utf8).write(to: secretDirFile)
            let secretSingleFile = temporary.appendingPathComponent("denied-single-secret")
            try Data("single-secret".utf8).write(to: secretSingleFile)

            let strictDirWrapped = try Sandbox.wrap(
                executable: "/bin/sh", arguments: ["-c", "cat '\(secretDirFile.path)'"], mode: .strict, workspace: checkout,
                allowTempDirectory: false, deniedReadPaths: [secretDir], denyNetwork: true)
            let strictDirResult = try CommandRunner().run(
                strictDirWrapped.executable, strictDirWrapped.arguments, cwd: checkout)
            XCTAssertNotEqual(strictDirResult.status, 0)
            XCTAssertFalse(strictDirResult.output.contains("top-secret"))

            let strictFileWrapped = try Sandbox.wrap(
                executable: "/bin/sh", arguments: ["-c", "cat '\(secretSingleFile.path)'"], mode: .strict, workspace: checkout,
                allowTempDirectory: false, deniedReadPaths: [secretSingleFile], denyNetwork: true)
            let strictFileResult = try CommandRunner().run(
                strictFileWrapped.executable, strictFileWrapped.arguments, cwd: checkout)
            XCTAssertFalse(strictFileResult.output.contains("single-secret"))
            XCTAssertEqual(strictFileResult.stdout, "")

            let netWrapped = try Sandbox.wrap(
                executable: "/bin/sh", arguments: ["-c", "{ read -r _hdr && ! read -r _route; } < /proc/net/route"],
                mode: .strict, workspace: checkout, allowTempDirectory: false, denyNetwork: true)
            let netResult = try CommandRunner().run(netWrapped.executable, netWrapped.arguments, cwd: checkout)
            XCTAssertEqual(netResult.status, 0, "Expected --unshare-net to isolate routing table: \(netResult.output)")
        }

        func testLinuxBwrapRunnerAppliesWorkspaceSandboxToChecks() async throws {
            try requireLinuxBwrapRuntime()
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

        func testLinuxBwrapDiagnoseChecksAppliesSandboxAndScrubsSensitiveEnvironment() async throws {
            try requireLinuxBwrapRuntime()
            setenv("SWAG_LINUX_DIAGNOSE_SECRET_API_KEY", "secret-val", 1)
            setenv("SWAG_LINUX_DIAGNOSE_ALLOWED_TOKEN", "allowed-val", 1)
            defer {
                unsetenv("SWAG_LINUX_DIAGNOSE_SECRET_API_KEY")
                unsetenv("SWAG_LINUX_DIAGNOSE_ALLOWED_TOKEN")
            }

            let runner = Runner(agent: .testAgent)
            let envProbe = #"printf '%s|%s' "$SWAG_LINUX_DIAGNOSE_SECRET_API_KEY" "$SWAG_LINUX_DIAGNOSE_ALLOWED_TOKEN""#
            let outsideFile = temporary.appendingPathComponent("linux-diagnose-outside.txt")

            var workspaceConfig = Configuration(agent: .testAgent)
            workspaceConfig.workspace.sandbox = .workspace
            workspaceConfig.workspace.sandboxEnv = ["SWAG_LINUX_DIAGNOSE_ALLOWED_TOKEN"]
            workspaceConfig.baseline = [envProbe]
            workspaceConfig.verification = ["test -s value.txt", "printf leak > '\(outsideFile.path)' || true"]
            let wsResults = try await runner.diagnoseChecks(at: checkout, configuration: workspaceConfig)
            XCTAssertEqual(wsResults.baseline.first?.status, 0, wsResults.baseline.first?.output ?? "")
            XCTAssertEqual(wsResults.baseline.first?.output, "|allowed-val")
            XCTAssertEqual(wsResults.verification.first?.status, 0, wsResults.verification.first?.output ?? "")
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: outsideFile.path),
                "Workspace sandbox in diagnoseChecks must not allow writes outside workspace on host")

            var strictConfig = Configuration(agent: .testAgent)
            strictConfig.workspace.sandbox = .strict
            strictConfig.workspace.sandboxEnv = ["SWAG_LINUX_DIAGNOSE_ALLOWED_TOKEN"]
            strictConfig.baseline = [envProbe]
            strictConfig.verification = ["{ read -r _hdr && ! read -r _route; } < /proc/net/route"]
            let strictResults = try await runner.diagnoseChecks(at: checkout, configuration: strictConfig)
            XCTAssertEqual(strictResults.baseline.first?.status, 0, strictResults.baseline.first?.output ?? "")
            XCTAssertEqual(strictResults.baseline.first?.output, "|allowed-val")
            XCTAssertEqual(
                strictResults.verification.first?.status, 0,
                "Expected strict bwrap sandbox to isolate network in diagnoseChecks: \(strictResults.verification.first?.output ?? "")"
            )
        }
    #endif

    func testDiagnoseChecksValidatesSandboxConfiguration() async throws {
        let runner = Runner(agent: .testAgent)
        var invalidWritable = Configuration(agent: .testAgent)
        invalidWritable.workspace.sandbox = .workspace
        invalidWritable.workspace.sandboxWritablePaths = ["~/.ssh"]
        invalidWritable.baseline = ["true"]
        await assertThrowsAsync(
            { try await runner.diagnoseChecks(at: self.checkout, configuration: invalidWritable) },
            "Expected diagnoseChecks to reject denied sandboxWritablePaths")

        var missingImage = Configuration(agent: .testAgent)
        missingImage.workspace.sandbox = .container
        missingImage.baseline = ["true"]
        await assertThrowsAsync(
            { try await runner.diagnoseChecks(at: self.checkout, configuration: missingImage) },
            "Expected diagnoseChecks to reject container sandbox without sandboxImage")
    }
}
