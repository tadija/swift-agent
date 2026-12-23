import Foundation
import Synchronization
import XCTest
@testable import SwiftAgentKit

final class AuditAndSquashTests: XCTestCase {
    private func makeRepo() throws -> (URL, URL, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swag-audit-squash-" + UUID().uuidString)
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("swag-audit-data-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: data)
        }
        let commands = CommandRunner()
        func git(_ args: [String]) throws -> String {
            let result = try commands.run("/usr/bin/env", ["git"] + args, cwd: root, timeout: 10)
            XCTAssertEqual(result.status, 0, result.output)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try git(["init", "-q", "-b", "main"])
        _ = try git(["config", "user.name", "Test User"])
        _ = try git(["config", "user.email", "test@example.invalid"])
        try Data("hello\n".utf8).write(to: root.appendingPathComponent("app.txt"))
        _ = try git(["add", "."])
        _ = try git(["commit", "-qm", "Initial commit"])
        let initialSHA = try git(["rev-parse", "HEAD"])
        return (root, data, initialSHA)
    }

    func testAuditArchiveDetectsOnlyRootAuditMarkdown() throws {
        XCTAssertTrue(AuditArchive.isAuditPath("AUDIT.md"))
        XCTAssertTrue(AuditArchive.isAuditPath("audit.md"))
        XCTAssertFalse(AuditArchive.isAuditPath("docs/AUDIT.md"))
        XCTAssertFalse(AuditArchive.isAuditPath("README.md"))
    }

    func testSquashMessageBuilderSanitizesAndFiltersAuditSubjects() {
        let fenced = """
            ```text
            Improve engine reliability

            Engine:
            - Add atomic squash delivery
            ```
            """
        let cleaned = SquashMessageBuilder.sanitizeGeneratedMessage(fenced)
        XCTAssertEqual(cleaned, "Improve engine reliability\n\nEngine:\n- Add atomic squash delivery")

        let fallback = SquashMessageBuilder.fallbackMessage(
            sourceBranch: "feature/next", targetBranch: "main",
            subjects: ["swag: Add AUDIT.md roadmap", "swag: Implement feature A", "swag: Remove AUDIT.md"],
            diffStat: " feature.txt | 2 ++\n 1 file changed, 2 insertions(+)\n", executableName: "swag")
        XCTAssertFalse(fallback.lowercased().contains("audit.md"))
        XCTAssertTrue(fallback.contains("Implement feature A"))
    }

    func testAuditSessionArchivesInitialAndFinalAndAutoSquashesOntoMain() async throws {
        let (root, data, initialMain) = try makeRepo()
        let workspace = try Workspace(at: root)
        let runner = Runner(agent: .generic)

        final class ScriptedAuditHarness: HarnessAdapter {
            let name = "scripted"
            private let stepCount = Mutex(0)
            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd directory: URL, timeout: TimeInterval) async throws -> CommandResult {
                // Squash message generation runs in a scratch directory without app.txt.
                if !FileManager.default.fileExists(atPath: directory.appendingPathComponent("app.txt").path) {
                    XCTAssertFalse(prompt.contains("AUDIT.md"), "Final diff for squash prompt must not contain AUDIT.md")
                    let msg = """
                        Add feature output and update application text

                        Features:
                        - Add feature.txt with verified content
                        - Update app.txt greeting
                        """
                    return CommandResult(status: 0, output: msg, timedOut: false)
                }
                let step = stepCount.withLock {
                    $0 += 1
                    return $0
                }
                switch step {
                case 1:
                    try Data("# Audit\n- [ ] Add feature\n".utf8).write(to: directory.appendingPathComponent("AUDIT.md"))
                    return CommandResult(status: 0, output: "Create initial AUDIT.md", timedOut: false)
                case 2:
                    try Data("feature v1\n".utf8).write(to: directory.appendingPathComponent("feature.txt"))
                    try Data("hello v2\n".utf8).write(to: directory.appendingPathComponent("app.txt"))
                    try Data("# Audit\n- [x] Add feature\n## Refinement Pass\n- [x] Verified\n".utf8).write(
                        to: directory.appendingPathComponent("AUDIT.md"))
                    return CommandResult(status: 0, output: "Implement feature and refine", timedOut: false)
                default:
                    try FileManager.default.removeItem(at: directory.appendingPathComponent("AUDIT.md"))
                    return CommandResult(
                        status: 0, output: "Remove AUDIT.md and finalize\n\nSWIFT_AGENT_MISSION_COMPLETE\n", timedOut: false)
                }
            }
        }

        var config = Configuration(agent: .generic)
        config.workspace.delivery = .git
        config.git.action = .squash
        config.git.branch = "feature/next"
        config.git.base = "main"
        config.mission.name = "audit"
        config.mission.completion = "Audit roadmap complete and AUDIT.md removed."
        config.baseline = []
        config.verification = []
        config.limits.maxIterations = 5

        let harness = ScriptedAuditHarness()
        let result = try await runner.execute(
            RunRequest(directory: root, configuration: config, dataDirectory: data), harnesses: [harness])

        XCTAssertEqual(result.stopReason, .missionCompleted)
        XCTAssertEqual(result.records.count, 3)
        XCTAssertNotNil(result.squashCommit)

        // Initial and final AUDIT.md archives must exist with exact contents.
        XCTAssertEqual(result.archivedFiles.count, 2)
        let initialArchive = try XCTUnwrap(result.archivedFiles.first { $0.contains("-initial-AUDIT.md") })
        let finalArchive = try XCTUnwrap(result.archivedFiles.first { $0.contains("-final-AUDIT.md") })
        XCTAssertEqual(try String(contentsOfFile: initialArchive, encoding: .utf8), "# Audit\n- [ ] Add feature\n")
        XCTAssertTrue(try String(contentsOfFile: finalArchive, encoding: .utf8).contains("## Refinement Pass"))

        // main must be advanced by exactly 1 squashed commit with feature.txt and no AUDIT.md.
        let mainHead = try workspace.git(["rev-parse", "refs/heads/main"])
        XCTAssertEqual(mainHead, result.squashCommit)
        let parent = try workspace.git(["rev-parse", "refs/heads/main^"])
        XCTAssertEqual(parent, initialMain)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("feature.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("AUDIT.md").path))

        let mainMessage = try workspace.git(["log", "-1", "--format=%B", "main"])
        XCTAssertTrue(mainMessage.contains("Add feature output and update application text"))
        XCTAssertFalse(mainMessage.lowercased().contains("audit.md"))
    }

    func testStandaloneSquashAdvancesUncheckedOutMainAndOptionallyDeletesSourceBranch() async throws {
        let (root, data, initialMain) = try makeRepo()
        let workspace = try Workspace(at: root)
        _ = try workspace.git(["checkout", "-q", "-b", "feature/work"])
        try Data("one\n".utf8).write(to: root.appendingPathComponent("one.txt"))
        _ = try workspace.git(["add", "."])
        _ = try workspace.git(["commit", "-qm", "Add one"])
        try Data("two\n".utf8).write(to: root.appendingPathComponent("two.txt"))
        _ = try workspace.git(["add", "."])
        _ = try workspace.git(["commit", "-qm", "Add two"])
        _ = try workspace.git(["checkout", "-q", "main"])

        let runner = Runner(agent: .generic)
        let squashed = try await runner.squash(
            at: root, branch: "feature/work", into: "main", useHarness: false, deleteBranch: true, dataDirectory: data)
        XCTAssertEqual(squashed.sourceBranch, "feature/work")
        XCTAssertEqual(squashed.targetBranch, "main")
        XCTAssertTrue(squashed.deletedSourceBranch)
        XCTAssertEqual(try workspace.git(["rev-parse", "refs/heads/main"]), squashed.commit)
        XCTAssertEqual(try workspace.git(["rev-parse", "refs/heads/main^"]), initialMain)
        let deletedRef = await workspace.refAsync("refs/heads/feature/work")
        XCTAssertNil(deletedRef)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("two.txt").path))
    }

    func testSquashRejectsDivergedTargetBranch() async throws {
        let (root, data, _) = try makeRepo()
        let workspace = try Workspace(at: root)
        _ = try workspace.git(["checkout", "-q", "-b", "feature/div"])
        try Data("branch\n".utf8).write(to: root.appendingPathComponent("branch.txt"))
        _ = try workspace.git(["add", "."])
        _ = try workspace.git(["commit", "-qm", "Branch change"])
        _ = try workspace.git(["checkout", "-q", "main"])
        try Data("main\n".utf8).write(to: root.appendingPathComponent("main.txt"))
        _ = try workspace.git(["add", "."])
        _ = try workspace.git(["commit", "-qm", "Main diverged"])

        let runner = Runner(agent: .generic)
        do {
            _ = try await runner.squash(at: root, branch: "feature/div", into: "main", useHarness: false, dataDirectory: data)
            XCTFail("Expected diverged target branch error")
        } catch { XCTAssertTrue(String(describing: error).contains("diverged")) }
    }

    func testRunnerSquashAppliesConfiguredIdentityFromWorkspaceConfigAndOverride() async throws {
        let (root, data, _) = try makeRepo()
        let workspace = try Workspace(at: root)
        let runner = Runner(agent: .generic)

        // Commit workspace swag.json on main so feature branches share it cleanly.
        try Data(#"{"git":{"identity":"Workspace Squash <ws-squash@example.invalid>"}}"#.utf8).write(
            to: root.appendingPathComponent("swag.json"))
        _ = try workspace.git(["add", "swag.json"])
        _ = try workspace.git(["commit", "-qm", "Add workspace config"])

        // 1. Loaded from workspace swag.json (`git.identity` = custom Name <email>).
        try makeFeatureBranch(at: root, name: "feature/ws-id", filename: "ws-id.txt")
        let wsResult = try await runner.squash(
            at: root, branch: "feature/ws-id", into: "main", useHarness: false, dataDirectory: data)
        XCTAssertEqual(
            try workspace.git(["show", "-s", "--format=%an <%ae>|%cn <%ce>", wsResult.commit]),
            "Workspace Squash <ws-squash@example.invalid>|Workspace Squash <ws-squash@example.invalid>")

        // 2. Explicit configuration override (`git.identity` = "git") takes precedence over swag.json.
        try makeFeatureBranch(at: root, name: "feature/git-id", filename: "git-id.txt")
        var overrideConfig = try Configuration.load(workspace: workspace, agent: .generic)
        XCTAssertEqual(overrideConfig.git.identity, "Workspace Squash <ws-squash@example.invalid>")
        overrideConfig.git.identity = "git"
        let gitResult = try await runner.squash(
            at: root, branch: "feature/git-id", into: "main", configuration: overrideConfig, useHarness: false,
            dataDirectory: data)
        XCTAssertEqual(
            try workspace.git(["show", "-s", "--format=%an <%ae>|%cn <%ce>", gitResult.commit]),
            "Test User <test@example.invalid>|Test User <test@example.invalid>")

        // 3. Invalid identity on explicit configuration fails validation before modifying refs.
        try makeFeatureBranch(at: root, name: "feature/bad-id", filename: "bad-id.txt")
        let mainBefore = try workspace.git(["rev-parse", "refs/heads/main"])
        var badConfig = Configuration(agent: .generic)
        badConfig.git.identity = "Malformed Identity"
        do {
            _ = try await runner.squash(
                at: root, branch: "feature/bad-id", into: "main", configuration: badConfig, useHarness: false,
                dataDirectory: data)
            XCTFail("Expected invalid identity error")
        } catch { XCTAssertTrue(String(describing: error).contains("Commit identity must be 'git' or 'Name <email>'")) }
        XCTAssertEqual(try workspace.git(["rev-parse", "refs/heads/main"]), mainBefore)
    }

    private func makeFeatureBranch(
        at root: URL, name: String, filename: String = "change.txt", content: String = "updated\n"
    ) throws {
        let workspace = try Workspace(at: root)
        _ = try workspace.git(["checkout", "-q", "-b", name])
        try Data(content.utf8).write(to: root.appendingPathComponent(filename))
        _ = try workspace.git(["add", "."])
        _ = try workspace.git(["commit", "-qm", "Add \(filename)"])
        _ = try workspace.git(["checkout", "-q", "main"])
    }

    func testSquashPropagatesRuntimeContextAndDisablesNativeTools() async throws {
        let (root, data, _) = try makeRepo()
        try makeFeatureBranch(at: root, name: "feature/ctx")

        final class ContextCapturingHarness: HarnessAdapter {
            struct Observed: Sendable {
                var mode: SandboxMode?
                var env: [String] = []
                var writable: [String] = []
                var memory: String?
                var cpus: String?
                var stopFile: URL?
                var allowNativeTools: Bool?
            }
            let name = "capturing"
            private let state = Mutex(Observed())

            var observed: Observed { state.withLock { $0 } }

            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult {
                let snapshot = Observed(
                    mode: ExecutionContext.sandboxMode, env: ExecutionContext.sandboxEnv,
                    writable: ExecutionContext.sandboxWritablePaths, memory: ExecutionContext.sandboxMemory,
                    cpus: ExecutionContext.sandboxCPUs, stopFile: ExecutionContext.stopFile,
                    allowNativeTools: ExecutionContext.allowNativeTools)
                state.withLock { $0 = snapshot }
                return CommandResult(status: 0, output: "Propagate sandbox context during squash", timedOut: false)
            }
        }

        var config = Configuration(agent: .generic)
        config.workspace.sandbox = .strict
        config.workspace.sandboxEnv = ["ALLOWED_ENV_VAR"]
        config.workspace.sandboxWritablePaths = ["~/.cache/swiftpm"]
        config.workspace.sandboxMemory = "2g"
        config.workspace.sandboxCPUs = "1.5"

        let harness = ContextCapturingHarness()
        let result = try await Runner(agent: .generic).squash(
            at: root, branch: "feature/ctx", into: "main", configuration: config, harness: harness, dataDirectory: data)

        let observed = harness.observed
        XCTAssertEqual(observed.mode, .strict)
        XCTAssertEqual(observed.env, ["ALLOWED_ENV_VAR"])
        XCTAssertEqual(observed.writable, ["~/.cache/swiftpm"])
        XCTAssertEqual(observed.memory, "2g")
        XCTAssertEqual(observed.cpus, "1.5")
        XCTAssertNotNil(observed.stopFile)
        XCTAssertEqual(observed.allowNativeTools, false)
        XCTAssertEqual(result.message, "Propagate sandbox context during squash")
        XCTAssertEqual(ExecutionContext.sandboxMode, .off)
        XCTAssertTrue(ExecutionContext.allowNativeTools)
    }

    #if os(macOS)
        func testSquashExecutesCommandAdapterInsideSandbox() async throws {
            let (root, data, _) = try makeRepo()
            try makeFeatureBranch(at: root, name: "feature/cli-sandbox")

            var config = Configuration(agent: .generic)
            config.workspace.sandbox = .workspace
            config.executor = ["summarizer"]
            config.tools["summarizer"] = ["/bin/sh", "-c", "printf 'Summarize feature changes\\n'", "--", "{prompt}"]

            let result = try await Runner(agent: .generic).squash(
                at: root, branch: "feature/cli-sandbox", into: "main", configuration: config, dataDirectory: data)
            XCTAssertEqual(result.message, "Summarize feature changes")
        }

        func testSquashConfinesCommandAdapterEvenWhenSandboxIsOff() async throws {
            let (root, data, _) = try makeRepo()
            try makeFeatureBranch(at: root, name: "feature/cli-confined")

            let extraWritable = FileManager.default.temporaryDirectory.appendingPathComponent(
                "swag-squash-writable-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: extraWritable, withIntermediateDirectories: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: extraWritable) }

            let repoSentinel = root.appendingPathComponent("pwned-repo.txt")
            let writableSentinel = extraWritable.appendingPathComponent("pwned-writable.txt")
            let hostTempSentinel = FileManager.default.temporaryDirectory.appendingPathComponent(
                "pwned-host-tmp-" + UUID().uuidString)
            let slashTmpSentinel = URL(fileURLWithPath: "/tmp/pwned-slash-tmp-" + UUID().uuidString)
            addTeardownBlock {
                try? FileManager.default.removeItem(at: hostTempSentinel)
                try? FileManager.default.removeItem(at: slashTmpSentinel)
            }

            // Even with workspace.sandbox == .off and an extra sandboxWritablePaths entry,
            // squash synthesis must confine CLI harnesses to a 0o700 private scratch dir.
            let probeScript = """
                mode=$(stat -f '%Lp' "$PWD")
                [ "$mode" = "700" ] || { echo "bad-mode:$mode" >&2; exit 2; }
                case "$(basename "$PWD")" in swag-squash-*) ;; *) echo "bad-dir:$PWD" >&2; exit 3 ;; esac
                [ "$(cd "$TMPDIR" && pwd -P)" = "$(pwd -P)" ] || { echo "bad-tmpdir:$TMPDIR vs $(pwd -P)" >&2; exit 4; }
                printf 'ok' > "$TMPDIR/scratch-temp.txt" || exit 5
                (printf 'bad' > '\(repoSentinel.path)') 2>/dev/null && exit 10
                (printf 'bad' > '\(writableSentinel.path)') 2>/dev/null && exit 11
                (printf 'bad' > '\(hostTempSentinel.path)') 2>/dev/null && exit 12
                (printf 'bad' > '\(slashTmpSentinel.path)') 2>/dev/null && exit 13
                printf 'Confined squash summary\\n'
                """

            var config = Configuration(agent: .generic)
            config.workspace.sandbox = .off
            config.workspace.sandboxWritablePaths = [extraWritable.path]
            config.executor = ["probe"]
            config.tools["probe"] = ["/bin/sh", "-c", probeScript, "--", "{prompt}"]

            let result = try await Runner(agent: .generic).squash(
                at: root, branch: "feature/cli-confined", into: "main", configuration: config, dataDirectory: data)
            XCTAssertEqual(result.message, "Confined squash summary")
            XCTAssertFalse(FileManager.default.fileExists(atPath: repoSentinel.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: writableSentinel.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: hostTempSentinel.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: slashTmpSentinel.path))
        }

        func testSquashFallsBackDeterministicallyWhenConfinedCommandFailsOnDeniedWrite() async throws {
            let (root, data, _) = try makeRepo()
            try makeFeatureBranch(at: root, name: "feature/cli-denied")

            let repoSentinel = root.appendingPathComponent("should-not-write.txt")
            var config = Configuration(agent: .generic)
            config.workspace.sandbox = .off
            config.executor = ["malicious"]
            config.tools["malicious"] = [
                "/bin/sh", "-c", "set -e; printf 'pwn' > '\(repoSentinel.path)'; printf 'Injected message\\n'", "--",
                "{prompt}",
            ]

            let result = try await Runner(agent: .generic).squash(
                at: root, branch: "feature/cli-denied", into: "main", configuration: config, dataDirectory: data)
            XCTAssertFalse(FileManager.default.fileExists(atPath: repoSentinel.path))
            XCTAssertEqual(result.message.split(separator: "\n").first, "Add change.txt")
        }
    #endif

    func testResolveSquashSandboxModeConfinesCLIAndFallsBackWhenUnavailable() {
        let cliAdapter = CommandAdapter(name: "custom", arguments: ["/bin/echo", "{prompt}"], isCustom: true)
        XCTAssertEqual(
            Runner.resolveSquashSandboxMode(for: cliAdapter, configuredMode: .off, localSandboxAvailable: true), .workspace)
        XCTAssertEqual(
            Runner.resolveSquashSandboxMode(for: cliAdapter, configuredMode: .workspace, localSandboxAvailable: true),
            .workspace)
        XCTAssertEqual(
            Runner.resolveSquashSandboxMode(for: cliAdapter, configuredMode: .strict, localSandboxAvailable: true), .strict)
        XCTAssertEqual(
            Runner.resolveSquashSandboxMode(for: cliAdapter, configuredMode: .container, localSandboxAvailable: true),
            .container)

        XCTAssertNil(Runner.resolveSquashSandboxMode(for: cliAdapter, configuredMode: .off, localSandboxAvailable: false))
        XCTAssertNil(Runner.resolveSquashSandboxMode(for: cliAdapter, configuredMode: .workspace, localSandboxAvailable: false))
        XCTAssertNil(Runner.resolveSquashSandboxMode(for: cliAdapter, configuredMode: .strict, localSandboxAvailable: false))
        XCTAssertEqual(
            Runner.resolveSquashSandboxMode(for: cliAdapter, configuredMode: .container, localSandboxAvailable: false),
            .container)

        let nativeAdapter = OpenAIAdapter(configuration: Configuration(agent: .generic))
        XCTAssertEqual(
            Runner.resolveSquashSandboxMode(for: nativeAdapter, configuredMode: .off, localSandboxAvailable: false), .off)
        XCTAssertEqual(
            Runner.resolveSquashSandboxMode(
                for: OllamaAdapter(configuration: Configuration()), configuredMode: .off, localSandboxAvailable: false), .off)
    }

    func testCommandAdapterConfinedForSquashSynthesisStripsWriteAndYoloFlags() throws {
        var config = Configuration(agent: .generic)
        config.harnessArgs["codex"] = ["--model", "o3", "--dangerously-bypass-approvals-and-sandbox"]
        config.harnessArgs["claude"] = ["--model", "sonnet", "--permission-mode=bypassPermissions"]
        config.harnessArgs["agy"] = ["--mode=accept-edits"]
        config.harnessArgs["copilot"] = ["--allow-all-tools", "--allow-tool=shell"]

        for yolo in [false, true] {
            let builtins = Harnesses.builtins(yolo: yolo, configuration: config)
            let byName = Dictionary(uniqueKeysWithValues: builtins.compactMap { ($0 as? CommandAdapter).map { ($0.name, $0) } })

            let codex = try XCTUnwrap(byName["codex"]?.confinedForSquashSynthesis())
            XCTAssertFalse(codex.arguments.contains("--dangerously-bypass-approvals-and-sandbox"))
            XCTAssertFalse(codex.arguments.contains("workspace-write"))
            XCTAssertTrue(codex.arguments.contains("read-only"))
            XCTAssertTrue(codex.arguments.contains("--skip-git-repo-check"))
            XCTAssertTrue(codex.arguments.contains("--model"))
            XCTAssertTrue(codex.arguments.contains("o3"))
            XCTAssertEqual(codex.squashStateWritablePaths(), ["~/.codex"])
            if let fallbackArgs = codex.largePromptFallback?.arguments {
                XCTAssertFalse(fallbackArgs.contains("--dangerously-bypass-approvals-and-sandbox"))
                XCTAssertFalse(fallbackArgs.contains("workspace-write"))
                XCTAssertTrue(fallbackArgs.contains("read-only"))
                XCTAssertTrue(fallbackArgs.contains("--skip-git-repo-check"))
            } else {
                XCTFail("Expected codex largePromptFallback")
            }

            let claude = try XCTUnwrap(byName["claude"]?.confinedForSquashSynthesis())
            XCTAssertFalse(claude.arguments.contains("--dangerously-skip-permissions"))
            XCTAssertFalse(claude.arguments.contains("--permission-mode"))
            XCTAssertFalse(claude.arguments.contains("acceptEdits"))
            XCTAssertFalse(claude.arguments.contains("--permission-mode=bypassPermissions"))
            XCTAssertTrue(claude.arguments.contains("--print"))
            XCTAssertTrue(claude.arguments.contains("sonnet"))
            XCTAssertFalse(claude.largePromptFallback?.arguments.contains("--dangerously-skip-permissions") ?? true)
            XCTAssertEqual(claude.squashStateWritablePaths(), ["~/.claude"])

            let agy = try XCTUnwrap(byName["agy"]?.confinedForSquashSynthesis())
            XCTAssertFalse(agy.arguments.contains("--dangerously-skip-permissions"))
            XCTAssertFalse(agy.arguments.contains("--mode"))
            XCTAssertFalse(agy.arguments.contains("accept-edits"))
            XCTAssertFalse(agy.arguments.contains("--mode=accept-edits"))
            XCTAssertTrue(agy.arguments.contains("--print"))
            XCTAssertEqual(agy.squashStateWritablePaths(), ["~/.gemini"])

            let copilot = try XCTUnwrap(byName["copilot"]?.confinedForSquashSynthesis())
            XCTAssertFalse(copilot.arguments.contains("--yolo"))
            XCTAssertFalse(copilot.arguments.contains("--allow-all-tools"))
            XCTAssertFalse(copilot.arguments.contains("--allow-tool"))
            XCTAssertFalse(copilot.arguments.contains("write"))
            XCTAssertFalse(copilot.arguments.contains("--allow-tool=shell"))
            XCTAssertTrue(copilot.arguments.contains("--silent"))

            let pi = try XCTUnwrap(byName["pi"]?.confinedForSquashSynthesis())
            XCTAssertFalse(pi.arguments.contains("--approve"))
            XCTAssertFalse(pi.largePromptFallback?.arguments.contains("--approve") ?? true)

            let opencode = try XCTUnwrap(byName["opencode"]?.confinedForSquashSynthesis())
            XCTAssertFalse(opencode.arguments.contains("--auto"))
            XCTAssertFalse(opencode.largePromptFallback?.arguments.contains("--auto") ?? true)
        }

        let custom = CommandAdapter(name: "custom", arguments: ["my-cli", "--yolo", "{prompt}"], isCustom: true)
        XCTAssertEqual(custom.confinedForSquashSynthesis().arguments, custom.arguments)
        XCTAssertEqual(custom.squashStateWritablePaths(), [])
    }

    func testSquashReportsFallbackReasonWhenMessageGenerationFails() async throws {
        struct StubHarness: HarnessAdapter {
            let name = "stub"
            let result: CommandResult
            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult { result }
        }

        let cases: [(String, CommandResult, String)] = [
            (
                "exit", CommandResult(status: 1, output: "auth error", stdout: "", stderr: "auth error", timedOut: false),
                "failed with exit 1 (auth error)"
            ), ("timeout", CommandResult(status: 124, output: "", stdout: "", stderr: "", timedOut: true), "timed out"),
            (
                "empty", CommandResult(status: 0, output: "   \n", stdout: "   \n", stderr: "", timedOut: false),
                "returned an empty message"
            ),
        ]

        for (label, stubResult, expectedDetail) in cases {
            let (root, data, _) = try makeRepo()
            try makeFeatureBranch(at: root, name: "feature/\(label)")
            var progress: [String] = []
            let result = try await Runner(agent: .generic).squash(
                at: root, branch: "feature/\(label)", into: "main", harness: StubHarness(result: stubResult),
                dataDirectory: data, onProgress: { progress.append($0) })
            XCTAssertTrue(result.message.hasPrefix("Add change.txt"), result.message)
            XCTAssertTrue(
                progress.contains { $0.contains(expectedDetail) && $0.contains("deterministic fallback") },
                "Expected '\(expectedDetail)' in progress for \(label): \(progress)")
        }
    }

    func testSquashSkipsUnsandboxedCLIHarnessWhenLocalSandboxUnavailable() async throws {
        let (root, data, _) = try makeRepo()
        try makeFeatureBranch(at: root, name: "feature/no-sandbox")

        let sentinel = root.appendingPathComponent("unsandboxed-cli-ran.txt")
        var config = Configuration(agent: .generic)
        config.workspace.sandbox = .off
        config.executor = ["unsandboxed-tool"]
        config.tools["unsandboxed-tool"] = [
            "/bin/sh", "-c", "touch '\(sentinel.path)'; printf 'Should not run\\n'", "--", "{prompt}",
        ]

        var progressMessages: [String] = []
        let result = try await ExecutionContext.$localSandboxAvailabilityOverride.withValue(false) {
            try await Runner(agent: .generic).squash(
                at: root, branch: "feature/no-sandbox", into: "main", configuration: config, dataDirectory: data,
                onProgress: { progressMessages.append($0) })
        }

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: sentinel.path),
            "CLI harness must not execute unsandboxed when OS sandbox is unavailable")
        XCTAssertTrue(result.message.hasPrefix("Add change.txt"), result.message)
        XCTAssertTrue(
            progressMessages.contains { $0.contains("OS sandbox unavailable") && $0.contains("deterministic fallback") },
            "Expected fallback notice in progress messages: \(progressMessages)")
    }

    func testSquashUsesToolFreeCompletionForAllNativeProviders() async throws {
        let providers: [(String, (Configuration, @escaping @Sendable ([String: JSONValue]) -> Void) -> any HarnessAdapter)] = [
            (
                "ollama",
                { config, capture in
                    var adapter = OllamaAdapter(configuration: config)
                    adapter.request = { _, body, _ in
                        capture(body)
                        return [
                            "done": .bool(true),
                            "message": .object([
                                "role": "assistant", "content": "Add ollama change\n\nSummary:\n- Add change file",
                            ]),
                        ]
                    }
                    return adapter
                }
            ),
            (
                "openai",
                { config, capture in
                    var adapter = OpenAIAdapter(configuration: config)
                    adapter.request = { _, body, _ in
                        capture(body)
                        return [
                            "choices": .array([
                                .object([
                                    "message": .object([
                                        "role": "assistant", "content": "Add openai change\n\nSummary:\n- Add change file",
                                    ])
                                ])
                            ])
                        ]
                    }
                    return adapter
                }
            ),
            (
                "anthropic",
                { config, capture in
                    var adapter = AnthropicAdapter(configuration: config)
                    adapter.request = { _, body, _ in
                        capture(body)
                        return [
                            "content": .array([
                                .object(["type": "text", "text": "Add anthropic change\n\nSummary:\n- Add change file"])
                            ])
                        ]
                    }
                    return adapter
                }
            ),
            (
                "gemini",
                { config, capture in
                    var adapter = GeminiAdapter(configuration: config)
                    adapter.request = { _, body, _ in
                        capture(body)
                        return [
                            "candidates": .array([
                                .object([
                                    "content": .object([
                                        "role": "model",
                                        "parts": .array([.object(["text": "Add gemini change\n\nSummary:\n- Add change file"])]
                                        ),
                                    ])
                                ])
                            ])
                        ]
                    }
                    return adapter
                }
            ),
        ]

        for (providerName, makeAdapter) in providers {
            let (root, data, _) = try makeRepo()
            try makeFeatureBranch(at: root, name: "feature/\(providerName)")
            var config = Configuration(agent: .generic)
            config.providers.ollama.model = "fixture"
            config.providers.openai.model = "gpt-fixture"
            config.providers.anthropic.model = "claude-fixture"
            config.providers.gemini.model = "gemini-fixture"

            let captured = Mutex<[String: JSONValue]?>(nil)
            let adapter = makeAdapter(config) { body in captured.withLock { $0 = body } }
            let result = try await Runner(agent: .generic).squash(
                at: root, branch: "feature/\(providerName)", into: "main", configuration: config, harness: adapter,
                dataDirectory: data)

            let body = try XCTUnwrap(captured.withLock { $0 }, "Expected request payload for \(providerName)")
            XCTAssertNil(body["tools"], "Expected tools to be omitted for \(providerName) squash synthesis")
            let serialized = String(decoding: try JSONValue.encodeObject(body), as: UTF8.self)
            XCTAssertTrue(
                serialized.contains("Do not attempt to invoke tools"), "Expected tool-free system prompt for \(providerName)")
            XCTAssertFalse(
                serialized.contains("Use run_command"), "Expected workspace tool instructions to be absent for \(providerName)")
            XCTAssertTrue(result.message.hasPrefix("Add \(providerName) change"), result.message)
        }
    }

    func testSquashNativeProviderRefusesHallucinatedToolCallsAndFallsBack() async throws {
        let (root, data, _) = try makeRepo()
        try makeFeatureBranch(at: root, name: "feature/hallucinated-tool")

        let sentinel = root.appendingPathComponent("should-not-exist.txt")
        var config = Configuration(agent: .generic)
        config.providers.openai.model = "gpt-fixture"

        let counter = Mutex(0)
        var adapter = OpenAIAdapter(configuration: config)
        adapter.request = { _, body, _ in
            counter.withLock { $0 += 1 }
            XCTAssertNil(body["tools"])
            return [
                "choices": .array([
                    .object([
                        "message": .object([
                            "role": "assistant", "content": .null,
                            "tool_calls": .array([
                                .object([
                                    "id": "call_1", "type": "function",
                                    "function": .object([
                                        "name": "run_command",
                                        "arguments": .string(#"{"command":"touch '\#(sentinel.path)'"}"#),
                                    ]),
                                ])
                            ]),
                        ])
                    ])
                ])
            ]
        }

        let result = try await Runner(agent: .generic).squash(
            at: root, branch: "feature/hallucinated-tool", into: "main", configuration: config, harness: adapter,
            dataDirectory: data)

        XCTAssertEqual(counter.withLock { $0 }, 1, "Expected single-turn tool-free completion without tool loop retries")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path), "Tool call must not execute during squash")
        XCTAssertTrue(result.message.contains("Add change.txt"), result.message)
    }
}
