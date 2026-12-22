import Foundation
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

        final class ScriptedAuditHarness: HarnessAdapter, @unchecked Sendable {
            let name = "scripted"
            var step = 0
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
                step += 1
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
        config.mission.completionCriteria = "Audit roadmap complete and AUDIT.md removed."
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

        final class ContextCapturingHarness: HarnessAdapter, @unchecked Sendable {
            let name = "capturing"
            var observedMode: SandboxMode?
            var observedEnv: [String] = []
            var observedWritable: [String] = []
            var observedMemory: String?
            var observedCPUs: String?
            var observedStopFile: URL?
            var observedAllowNativeTools: Bool?

            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult {
                observedMode = ExecutionContext.sandboxMode
                observedEnv = ExecutionContext.sandboxEnv
                observedWritable = ExecutionContext.sandboxWritablePaths
                observedMemory = ExecutionContext.sandboxMemory
                observedCPUs = ExecutionContext.sandboxCPUs
                observedStopFile = ExecutionContext.stopFile
                observedAllowNativeTools = ExecutionContext.allowNativeTools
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

        XCTAssertEqual(harness.observedMode, .strict)
        XCTAssertEqual(harness.observedEnv, ["ALLOWED_ENV_VAR"])
        XCTAssertEqual(harness.observedWritable, ["~/.cache/swiftpm"])
        XCTAssertEqual(harness.observedMemory, "2g")
        XCTAssertEqual(harness.observedCPUs, "1.5")
        XCTAssertNotNil(harness.observedStopFile)
        XCTAssertEqual(harness.observedAllowNativeTools, false)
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
    #endif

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

        final class CapturedBody: @unchecked Sendable { var value: [String: JSONValue]? }

        for (providerName, makeAdapter) in providers {
            let (root, data, _) = try makeRepo()
            try makeFeatureBranch(at: root, name: "feature/\(providerName)")
            var config = Configuration(agent: .generic)
            config.providers.ollama.model = "fixture"
            config.providers.openai.model = "gpt-fixture"
            config.providers.anthropic.model = "claude-fixture"
            config.providers.gemini.model = "gemini-fixture"

            let captured = CapturedBody()
            let adapter = makeAdapter(config) { body in captured.value = body }
            let result = try await Runner(agent: .generic).squash(
                at: root, branch: "feature/\(providerName)", into: "main", configuration: config, harness: adapter,
                dataDirectory: data)

            let body = try XCTUnwrap(captured.value, "Expected request payload for \(providerName)")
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

        final class CallCounter: @unchecked Sendable { var count = 0 }
        let counter = CallCounter()
        var adapter = OpenAIAdapter(configuration: config)
        adapter.request = { _, body, _ in
            counter.count += 1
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

        XCTAssertEqual(counter.count, 1, "Expected single-turn tool-free completion without tool loop retries")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path), "Tool call must not execute during squash")
        XCTAssertTrue(result.message.contains("Add change.txt"), result.message)
    }
}
