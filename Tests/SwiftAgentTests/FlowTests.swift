import Foundation
import Synchronization
import XCTest
@testable import SwiftAgentKit

final class FlowTests: XCTestCase {
    private func makeRepo() throws -> (URL, URL, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swag-flow-" + UUID().uuidString)
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("swag-flow-data-" + UUID().uuidString)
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
        _ = try git(["config", "user.name", "Flow User"])
        _ = try git(["config", "user.email", "flow@example.invalid"])
        try Data("base\n".utf8).write(to: root.appendingPathComponent("app.txt"))
        _ = try git(["add", "."])
        _ = try git(["commit", "-qm", "Initial commit"])
        let initialSHA = try git(["rev-parse", "HEAD"])
        return (root, data, initialSHA)
    }

    func testBundledFlowsValidateAndDiscoverWithWorkspacePrecedence() throws {
        let (root, _, _) = try makeRepo()
        let userDir = FileManager.default.temporaryDirectory.appendingPathComponent("swag-user-flows-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: userDir) }
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)

        let workspace = try Workspace(at: root)
        let bundled = try Flows.discover(workspace: workspace, userDirectory: userDir)
        XCTAssertEqual(bundled.map(\.name), ["audit", "plan-and-build"])
        for flow in bundled { try flow.validate() }

        // User flow with JSONC comments overrides bundled name.
        let userAudit = """
            {
              // Custom user audit flow
              "summary": "User override",
              "onComplete": "squash",
              "stages": [
                { "name": "only", "prompt": "Do one pass.", "maxIterations": 2 }
              ]
            }
            """
        try Data(userAudit.utf8).write(to: userDir.appendingPathComponent("audit.json"))
        let fromUser = try Flows.named("audit", workspace: workspace, userDirectory: userDir)
        XCTAssertEqual(fromUser.origin, "user")
        XCTAssertEqual(fromUser.summary, "User override")

        // Workspace flow shadows user flow.
        let localDir = root.appendingPathComponent("flows", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        let localAudit = """
            {
              "name": "audit",
              "summary": "Workspace override",
              "stages": [
                { "name": "one", "mission": "documentation", "maxIterations": 1 }
              ]
            }
            """
        try Data(localAudit.utf8).write(to: localDir.appendingPathComponent("audit.json"))
        let fromWorkspace = try Flows.named("audit", workspace: workspace, userDirectory: userDir)
        XCTAssertEqual(fromWorkspace.origin, "workspace")
        XCTAssertEqual(fromWorkspace.summary, "Workspace override")

        // Reject unknown keys and duplicate stage names.
        let badKeys = localDir.appendingPathComponent("bad-keys.json")
        try Data(#"{"unknownField":true,"stages":[{"name":"a","prompt":"hi"}]}"#.utf8).write(to: badKeys)
        XCTAssertThrowsError(try Flows.load(at: badKeys))
        try FileManager.default.removeItem(at: badKeys)

        let dupStages = localDir.appendingPathComponent("dup.json")
        try Data(#"{"stages":[{"name":"a","prompt":"hi"},{"name":"a","prompt":"bye"}]}"#.utf8).write(to: dupStages)
        XCTAssertThrowsError(try Flows.load(at: dupStages))
    }

    func testBundledAuditFlowExecutesAllFourStagesArchivesAndSquashes() async throws {
        let (root, data, initialMain) = try makeRepo()
        let workspace = try Workspace(at: root)
        let auditFlow = try Flows.named("audit", workspace: workspace)

        final class AuditFlowHarness: HarnessAdapter {
            let name = "flow-fixture"
            private let implementCount = Mutex(0)
            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd directory: URL, timeout: TimeInterval) async throws -> CommandResult {
                // Scratch directory call for squash message synthesis.
                if !FileManager.default.fileExists(atPath: directory.appendingPathComponent("app.txt").path) {
                    XCTAssertFalse(prompt.contains("AUDIT.md"), "Squash diff must not include deleted AUDIT.md")
                    let msg = """
                        Add core modules and polish application output

                        Modules:
                        - Add module-a.txt and module-b.txt
                        - Polish app.txt
                        """
                    return CommandResult(status: 0, output: msg, timedOut: false)
                }
                if prompt.contains("# Audit project and write roadmap") {
                    let audit = "# Project Audit\n- [ ] Add module A\n- [ ] Add module B\n"
                    try Data(audit.utf8).write(to: directory.appendingPathComponent("AUDIT.md"))
                    return CommandResult(
                        status: 0, output: "Created AUDIT.md\n\nSWIFT_AGENT_MISSION_COMPLETE\n", timedOut: false)
                }
                if prompt.contains("# Implement audit roadmap") {
                    let attempt = implementCount.withLock {
                        $0 += 1
                        return $0
                    }
                    if attempt == 1 {
                        try Data("module A\n".utf8).write(to: directory.appendingPathComponent("module-a.txt"))
                        try Data("# Project Audit\n- [x] Add module A\n- [ ] Add module B\n".utf8).write(
                            to: directory.appendingPathComponent("AUDIT.md"))
                        return CommandResult(status: 0, output: "Implemented module A", timedOut: false)
                    } else {
                        try Data("module B\n".utf8).write(to: directory.appendingPathComponent("module-b.txt"))
                        try Data("# Project Audit\n- [x] Add module A\n- [x] Add module B\n".utf8).write(
                            to: directory.appendingPathComponent("AUDIT.md"))
                        return CommandResult(
                            status: 0, output: "Implemented module B\n\nSWIFT_AGENT_MISSION_COMPLETE\n", timedOut: false)
                    }
                }
                if prompt.contains("# Refinement pass and weak-point audit") {
                    try Data("base polished\n".utf8).write(to: directory.appendingPathComponent("app.txt"))
                    let refined =
                        "# Project Audit\n- [x] Add module A\n- [x] Add module B\n\n## Refinement Pass\n- [x] Verified all weak points\n"
                    try Data(refined.utf8).write(to: directory.appendingPathComponent("AUDIT.md"))
                    return CommandResult(
                        status: 0, output: "Completed refinement pass\n\nSWIFT_AGENT_MISSION_COMPLETE\n", timedOut: false)
                }
                if prompt.contains("# Confirm audit and clean up") {
                    try FileManager.default.removeItem(at: directory.appendingPathComponent("AUDIT.md"))
                    return CommandResult(
                        status: 0, output: "Removed AUDIT.md\n\nSWIFT_AGENT_MISSION_COMPLETE\n", timedOut: false)
                }
                return CommandResult(status: 1, output: "Unexpected stage prompt", timedOut: false)
            }
        }

        var config = Configuration(agent: .generic)
        config.workspace.delivery = .git
        config.git.branch = "feature/next"
        config.git.base = "main"
        config.baseline = []
        config.verification = []

        var startedStages: [String] = []
        let runner = Runner(agent: .generic)
        let result = try await runner.executeFlow(
            FlowRunRequest(directory: root, flow: auditFlow, configuration: config, dataDirectory: data),
            harnesses: [AuditFlowHarness()], onStageStart: { stage, _, _ in startedStages.append(stage.name) })

        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(startedStages, ["assess", "implement", "refine", "finalize"])
        XCTAssertEqual(result.stages.map(\.result.records.count), [1, 2, 1, 1])

        // Initial & final AUDIT.md copies must be archived.
        XCTAssertEqual(result.archivedFiles.count, 2)
        XCTAssertTrue(result.archivedFiles.contains { $0.contains("-initial-AUDIT.md") })
        XCTAssertTrue(result.archivedFiles.contains { $0.contains("-final-AUDIT.md") })

        // Final squash commit on main contains module-a, module-b, polished app.txt, and NO AUDIT.md.
        let squash = try XCTUnwrap(result.squashResult)
        XCTAssertEqual(squash.sourceBranch, "feature/next")
        XCTAssertEqual(squash.targetBranch, "main")
        XCTAssertEqual(try workspace.git(["rev-parse", "refs/heads/main"]), squash.commit)
        XCTAssertEqual(try workspace.git(["rev-parse", "refs/heads/main^"]), initialMain)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("module-a.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("module-b.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("AUDIT.md").path))
        let msg = try workspace.git(["log", "-1", "--format=%B", "main"])
        XCTAssertTrue(msg.contains("Add core modules and polish application output"))
        XCTAssertFalse(msg.lowercased().contains("audit.md"))
    }

    func testFlowStopsOnIncompleteStageAndSkipsSquashUnlessAllowIncomplete() async throws {
        let (root, data, initialMain) = try makeRepo()
        let workspace = try Workspace(at: root)
        let failingFlow = Flow(
            name: "stop-test", summary: "Verify incomplete stage halts flow",
            stages: [
                FlowStage(
                    name: "first", prompt: "Never claim complete", completion: "Done", maxIterations: 1, allowIncomplete: false),
                FlowStage(name: "second", prompt: "Should not run", maxIterations: 1),
            ], delivery: .git, onComplete: .squash)

        final class NeverCompleteHarness: HarnessAdapter {
            let name = "never-complete"
            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd directory: URL, timeout: TimeInterval) async throws -> CommandResult {
                try Data("partial\n".utf8).write(to: directory.appendingPathComponent("partial.txt"))
                return CommandResult(status: 0, output: "Partial work", timedOut: false)
            }
        }

        var config = Configuration(agent: .generic)
        config.workspace.delivery = .git
        config.git.branch = "feature/partial"
        config.git.base = "main"
        config.baseline = []
        config.verification = []

        let runner = Runner(agent: .generic)
        let stopped = try await runner.executeFlow(
            FlowRunRequest(directory: root, flow: failingFlow, configuration: config, dataDirectory: data),
            harnesses: [NeverCompleteHarness()])
        XCTAssertFalse(stopped.succeeded)
        XCTAssertEqual(stopped.stages.map(\.name), ["first"])
        XCTAssertNil(stopped.squashResult)
        XCTAssertEqual(try workspace.git(["rev-parse", "refs/heads/main"]), initialMain)
    }

    func testAllowIncompleteContinuesToNextStageAndSquashes() async throws {
        let (root, data, initialMain) = try makeRepo()
        let workspace = try Workspace(at: root)
        let flow = Flow(
            name: "allow-incomplete", summary: "Proceed past bounded first stage",
            stages: [
                FlowStage(name: "first", prompt: "Stage one", maxIterations: 1, allowIncomplete: true),
                FlowStage(name: "second", prompt: "Stage two", completion: "Done", maxIterations: 1),
            ], delivery: .git, onComplete: .squash)

        final class TwoStageHarness: HarnessAdapter {
            let name = "two-stage"
            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd directory: URL, timeout: TimeInterval) async throws -> CommandResult {
                if !FileManager.default.fileExists(atPath: directory.appendingPathComponent("app.txt").path) {
                    return CommandResult(status: 0, output: "Apply two-stage flow changes", timedOut: false)
                }
                if prompt.contains("Stage one") {
                    try Data("one\n".utf8).write(to: directory.appendingPathComponent("one.txt"))
                    return CommandResult(status: 0, output: "Added one", timedOut: false)
                }
                try Data("two\n".utf8).write(to: directory.appendingPathComponent("two.txt"))
                return CommandResult(status: 0, output: "Added two\n\nSWIFT_AGENT_MISSION_COMPLETE\n", timedOut: false)
            }
        }

        var config = Configuration(agent: .generic)
        config.workspace.delivery = .git
        config.git.branch = "feature/two-stage"
        config.git.base = "main"
        config.baseline = []
        config.verification = []

        let result = try await Runner(agent: .generic).executeFlow(
            FlowRunRequest(directory: root, flow: flow, configuration: config, dataDirectory: data),
            harnesses: [TwoStageHarness()])
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.stages.map(\.name), ["first", "second"])
        XCTAssertNotNil(result.squashResult)
        XCTAssertEqual(try workspace.git(["rev-parse", "refs/heads/main^"]), initialMain)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("two.txt").path))
    }

    func testExampleFlowJSONsAndSchemaMatchBundledFlows() throws {
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let examplesURL = repoRoot.appendingPathComponent("Docs/Examples/flows.md")
        let markdown = try String(contentsOf: examplesURL, encoding: .utf8)
        var jsonBlocks: [String] = []
        var collecting = false
        var current: [String] = []
        for line in markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if !collecting, line.trimmingCharacters(in: .whitespaces) == "```json" {
                collecting = true
                current = []
            } else if collecting, line.trimmingCharacters(in: .whitespaces) == "```" {
                collecting = false
                jsonBlocks.append(current.joined(separator: "\n"))
            } else if collecting {
                current.append(line)
            }
        }
        let decoded = try jsonBlocks.map { block -> Flow in
            var copy = try JSONDecoder().decode(Flow.self, from: Data(block.utf8))
            copy.origin = "bundled"
            copy.sourcePath = nil
            return copy
        }
        XCTAssertEqual(decoded, Flows.bundled, "Docs/Examples/flows.md JSON blocks drifted from Flows.bundled")
        let schemaURL = repoRoot.appendingPathComponent("Docs/Schemas/flow.schema.json")
        let schemaData = try Data(contentsOf: schemaURL)
        let schema = try XCTUnwrap(JSONSerialization.jsonObject(with: schemaData) as? [String: Any])
        let topProps = try XCTUnwrap(schema["properties"] as? [String: Any])
        XCTAssertEqual(
            Set(topProps.keys), ["$schema", "name", "summary", "delivery", "onComplete", "deleteBranchOnSquash", "stages"])
        let stagesSchema = try XCTUnwrap(topProps["stages"] as? [String: Any])
        let stageItems = try XCTUnwrap(stagesSchema["items"] as? [String: Any])
        let stageProps = try XCTUnwrap(stageItems["properties"] as? [String: Any])
        XCTAssertEqual(
            Set(stageProps.keys),
            [
                "name", "mission", "prompt", "instructions", "completion", "mode", "tasks", "maxIterations", "harness",
                "reviewer", "skipChecks", "allowIncomplete",
            ])
    }

    func testFlowPRBodyFileWrittenPrivatelyInStateStoreAndCleanedUp() async throws {
        let (root, data, _) = try makeRepo()
        let bareRemote = FileManager.default.temporaryDirectory.appendingPathComponent("swag-flow-remote-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: bareRemote) }
        try FileManager.default.createDirectory(at: bareRemote, withIntermediateDirectories: true)

        let commands = CommandRunner()
        XCTAssertEqual(try commands.run("/usr/bin/env", ["git", "init", "--bare", "-q"], cwd: bareRemote).status, 0)
        XCTAssertEqual(
            try commands.run("/usr/bin/env", ["git", "remote", "add", "origin", bareRemote.path], cwd: root).status, 0)
        XCTAssertEqual(try commands.run("/usr/bin/env", ["git", "push", "-q", "-u", "origin", "main"], cwd: root).status, 0)

        final class SingleStageHarness: HarnessAdapter {
            let name = "pr-flow-fixture"
            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd directory: URL, timeout: TimeInterval) async throws -> CommandResult {
                try Data("updated\n".utf8).write(to: directory.appendingPathComponent("app.txt"))
                return CommandResult(status: 0, output: "Done\n\nSWIFT_AGENT_MISSION_COMPLETE\n", timedOut: false)
            }
        }

        final class CapturingPRProvider: PullRequestProvider {
            private struct Captured: Sendable {
                var bodyFile: URL?
                var bodyContent: String?
                var fileMode: Int?
                var dirMode: Int?
            }
            private let captured = Mutex(Captured())

            var capturedBodyFile: URL? { captured.withLock(\.bodyFile) }
            var capturedBodyContent: String? { captured.withLock(\.bodyContent) }
            var capturedFileMode: Int? { captured.withLock(\.fileMode) }
            var capturedDirMode: Int? { captured.withLock(\.dirMode) }

            func check(repository: Workspace, timeout: TimeInterval) async throws {}
            func publish(
                repository: Workspace, branch: String, base: String, title: String, bodyFile: URL, timeout: TimeInterval
            ) async throws -> String {
                let bodyContent = try String(contentsOf: bodyFile, encoding: .utf8)
                let fileAttrs = try FileManager.default.attributesOfItem(atPath: bodyFile.path)
                let fileMode = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue
                let dirAttrs = try FileManager.default.attributesOfItem(atPath: bodyFile.deletingLastPathComponent().path)
                let dirMode = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue
                captured.withLock {
                    $0.bodyFile = bodyFile
                    $0.bodyContent = bodyContent
                    $0.fileMode = fileMode
                    $0.dirMode = dirMode
                }
                return "https://example.invalid/org/repo/pull/42"
            }
        }

        let flow = Flow(
            name: "pr-body-test", summary: "Verify private PR body location",
            stages: [FlowStage(name: "work", prompt: "Update app", completion: "Done", maxIterations: 1)], delivery: .git,
            onComplete: .pr)
        var config = Configuration(agent: .generic)
        config.workspace.delivery = .git
        config.git.branch = "feature/pr-body"
        config.git.base = "main"
        config.baseline = []
        config.verification = []

        let provider = CapturingPRProvider()
        let runner = Runner(agent: .generic)
        runner.pullRequestProvider = provider
        let result = try await runner.executeFlow(
            FlowRunRequest(directory: root, flow: flow, configuration: config, dataDirectory: data),
            harnesses: [SingleStageHarness()])

        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.pullRequest, "https://example.invalid/org/repo/pull/42")

        let store = try StateStore(repository: Workspace(at: root), dataDirectory: data, agent: .generic)
        let bodyFile = try XCTUnwrap(provider.capturedBodyFile)
        XCTAssertEqual(
            bodyFile.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path,
            store.directory.standardizedFileURL.resolvingSymlinksInPath().path)
        XCTAssertEqual(provider.capturedFileMode, 0o600)
        XCTAssertEqual(provider.capturedDirMode, 0o700)
        XCTAssertTrue(provider.capturedBodyContent?.contains("Automated flow `pr-body-test`") == true)
        XCTAssertTrue(provider.capturedBodyContent?.contains("- work: 1 iteration(s)") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bodyFile.path))
    }

    func testFlowAllowsOptionalTopLevelSchemaAndRejectsInvalidOrNested() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("swag-flow-schema-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: fixture) }
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)

        for schema in [
            "https://raw.githubusercontent.com/tadija/swift-agent/main/Docs/Schemas/flow.schema.json",
            "../Docs/Schemas/flow.schema.json",
        ] {
            let file = fixture.appendingPathComponent("sample.json")
            try Data(
                """
                {
                  // Editor schema hint
                  "$schema": "\(schema)",
                  "summary": "Schema-annotated flow",
                  "stages": [{"name": "step", "prompt": "Do work"}]
                }
                """.utf8
            ).write(to: file)
            let loaded = try Flows.load(at: file)
            XCTAssertEqual(loaded.name, "sample")
            XCTAssertEqual(loaded.stages.count, 1)
            let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(loaded)) as? [String: Any])
            XCTAssertNil(encoded["$schema"])
        }

        for invalid in [
            #"{"$schema":null,"stages":[{"name":"a","prompt":"p"}]}"#, #"{"$schema":42,"stages":[{"name":"a","prompt":"p"}]}"#,
            #"{"$schema":"","stages":[{"name":"a","prompt":"p"}]}"#, #"{"$schema":"  ","stages":[{"name":"a","prompt":"p"}]}"#,
            #"{"$schema":"bad\nschema","stages":[{"name":"a","prompt":"p"}]}"#,
            #"{"stages":[{"$schema":"../Docs/Schemas/flow.schema.json","name":"a","prompt":"p"}]}"#,
        ] { XCTAssertThrowsError(try JSONDecoder().decode(Flow.self, from: Data(invalid.utf8)), invalid) }
    }

    private func assertLockBusy(in workspace: Workspace, agent: AgentDefinition = .generic, message: String) {
        let lockURL = workspace.commonDirectory.appendingPathComponent(agent.executableName + ".lock")
        do {
            let lock = try RepositoryLock(at: lockURL)
            lock.release()
            XCTFail("Expected workspace lock to be held: \(message)")
        } catch AgentError.workspaceBusy {
            // Expected: flow still owns the repository lock.
        } catch { XCTFail("Unexpected lock error (\(message)): \(error)") }
    }

    func testFlowHoldsRepositoryLockContinuouslyAcrossStagesAndFinalSquash() async throws {
        let (root, data, initialMain) = try makeRepo()
        let workspace = try Workspace(at: root)
        let flow = Flow(
            name: "lock-test", summary: "Verify continuous lock across stages and squash",
            stages: [
                FlowStage(name: "first", prompt: "Stage one", completion: "Done", maxIterations: 1),
                FlowStage(name: "second", prompt: "Stage two", completion: "Done", maxIterations: 1),
            ], delivery: .git, onComplete: .squash)

        var config = Configuration(agent: .generic)
        config.workspace.delivery = .git
        config.git.branch = "feature/locked"
        config.git.base = "main"
        config.baseline = []
        config.verification = []

        // Pre-held lock must reject executeFlow before creating any flow checkpoint.
        let lockURL = workspace.commonDirectory.appendingPathComponent("swag.lock")
        let heldLock = try RepositoryLock(at: lockURL)
        do {
            _ = try await Runner(agent: .generic).executeFlow(
                FlowRunRequest(directory: root, flow: flow, configuration: config, dataDirectory: data))
            heldLock.release()
            XCTFail("Expected executeFlow to fail with workspaceBusy when lock is held")
        } catch AgentError.workspaceBusy { heldLock.release() }
        XCTAssertNil(try Runner(agent: .generic).flowStatus(at: root, dataDirectory: data))

        final class LockCheckingHarness: HarnessAdapter {
            private struct Checks: Sendable {
                var stage1 = false
                var stage2 = false
                var squash = false
            }
            let name = "lock-checker"
            let lockURL: URL
            private let checks = Mutex(Checks())

            var checkedStage1: Bool { checks.withLock(\.stage1) }
            var checkedStage2: Bool { checks.withLock(\.stage2) }
            var checkedSquash: Bool { checks.withLock(\.squash) }

            init(lockURL: URL) { self.lockURL = lockURL }
            func detect(in directory: URL) async throws {}
            private func assertBusy(_ phase: String) {
                do {
                    let lock = try RepositoryLock(at: lockURL)
                    lock.release()
                    XCTFail("Lock was not held during \(phase)")
                } catch AgentError.workspaceBusy {} catch { XCTFail("Unexpected lock error in \(phase): \(error)") }
            }

            func run(prompt: String, cwd directory: URL, timeout: TimeInterval) async throws -> CommandResult {
                if !FileManager.default.fileExists(atPath: directory.appendingPathComponent("app.txt").path) {
                    assertBusy("final squash message generation")
                    checks.withLock { $0.squash = true }
                    return CommandResult(status: 0, output: "Apply locked flow changes", timedOut: false)
                }
                if prompt.contains("Stage one") {
                    assertBusy("stage 1")
                    checks.withLock { $0.stage1 = true }
                    try Data("one\n".utf8).write(to: directory.appendingPathComponent("one.txt"))
                    return CommandResult(status: 0, output: "Done 1\n\nSWIFT_AGENT_MISSION_COMPLETE\n", timedOut: false)
                }
                assertBusy("stage 2")
                checks.withLock { $0.stage2 = true }
                try Data("two\n".utf8).write(to: directory.appendingPathComponent("two.txt"))
                return CommandResult(status: 0, output: "Done 2\n\nSWIFT_AGENT_MISSION_COMPLETE\n", timedOut: false)
            }
        }

        let harness = LockCheckingHarness(lockURL: lockURL)
        let runner = Runner(agent: .generic)
        var observedStageStarts: [String] = []
        let result = try await runner.executeFlow(
            FlowRunRequest(directory: root, flow: flow, configuration: config, dataDirectory: data), harnesses: [harness],
            onStageStart: { stage, _, _ in
                observedStageStarts.append(stage.name)
                self.assertLockBusy(in: workspace, message: "onStageStart(\(stage.name))")
            })

        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(observedStageStarts, ["first", "second"])
        XCTAssertTrue(harness.checkedStage1)
        XCTAssertTrue(harness.checkedStage2)
        XCTAssertTrue(harness.checkedSquash)
        XCTAssertEqual(try workspace.git(["rev-parse", "refs/heads/main^"]), initialMain)

        // Lock must be released after executeFlow returns.
        let postLock = try RepositoryLock(at: lockURL)
        postLock.release()

        // Persisted checkpoint reports completed status and does not pollute iteration history.
        let status = try XCTUnwrap(try runner.flowStatus(at: root, dataDirectory: data))
        XCTAssertEqual(status.flowName, "lock-test")
        XCTAssertEqual(status.status, .completed)
        XCTAssertTrue(status.finalActionCompleted)
        XCTAssertEqual(status.squashCommit, result.squashResult?.commit)
        XCTAssertEqual(status.stages.map(\.status), [.completed, .completed])
        XCTAssertEqual(try runner.history(at: root, dataDirectory: data).count, 2)
    }

    func testFlowCheckpointAndResumeSkipsCompletedStagesAndReusesBranch() async throws {
        let (root, data, initialMain) = try makeRepo()
        let workspace = try Workspace(at: root)
        let flow = Flow(
            name: "resume-stages", summary: "Verify stage checkpoint resume",
            stages: [
                FlowStage(name: "s1", prompt: "Do S1", completion: "Done", maxIterations: 1),
                FlowStage(name: "s2", prompt: "Do S2", completion: "Done", maxIterations: 1),
                FlowStage(name: "s3", prompt: "Do S3", completion: "Done", maxIterations: 1),
            ], delivery: .git, onComplete: .squash)

        final class ResumableHarness: HarnessAdapter {
            let name = "resumable"
            private let s2Attempts = Mutex(0)
            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd directory: URL, timeout: TimeInterval) async throws -> CommandResult {
                if !FileManager.default.fileExists(atPath: directory.appendingPathComponent("app.txt").path) {
                    return CommandResult(status: 0, output: "Apply resumed three-stage flow", timedOut: false)
                }
                if prompt.contains("Do S1") {
                    try Data("s1\n".utf8).write(to: directory.appendingPathComponent("s1.txt"))
                    return CommandResult(status: 0, output: "Done s1\n\nSWIFT_AGENT_MISSION_COMPLETE\n", timedOut: false)
                }
                if prompt.contains("Do S2") {
                    let attempt = s2Attempts.withLock {
                        $0 += 1
                        return $0
                    }
                    if attempt == 1 {
                        try Data("s2 partial\n".utf8).write(to: directory.appendingPathComponent("s2.txt"))
                        return CommandResult(status: 0, output: "Partial s2 without completion marker", timedOut: false)
                    }
                    try Data("s2 final\n".utf8).write(to: directory.appendingPathComponent("s2.txt"))
                    return CommandResult(status: 0, output: "Done s2\n\nSWIFT_AGENT_MISSION_COMPLETE\n", timedOut: false)
                }
                if prompt.contains("Do S3") {
                    try Data("s3\n".utf8).write(to: directory.appendingPathComponent("s3.txt"))
                    return CommandResult(status: 0, output: "Done s3\n\nSWIFT_AGENT_MISSION_COMPLETE\n", timedOut: false)
                }
                return CommandResult(status: 1, output: "Unexpected prompt", timedOut: false)
            }
        }

        // Leave git.branch nil so the flow auto-generates a branch that --resume must reuse.
        var config = Configuration(agent: .generic)
        config.workspace.delivery = .git
        config.git.base = "main"
        config.baseline = []
        config.verification = []

        let harness = ResumableHarness()
        let runner = Runner(agent: .generic)

        let firstRun = try await runner.executeFlow(
            FlowRunRequest(directory: root, flow: flow, configuration: config, dataDirectory: data), harnesses: [harness])
        XCTAssertFalse(firstRun.succeeded)
        XCTAssertEqual(firstRun.stages.map(\.name), ["s1", "s2"])
        XCTAssertNil(firstRun.squashResult)

        let midCheckpointRaw = try await runner.flowStatusAsync(at: root, dataDirectory: data)
        let midCheckpoint = try XCTUnwrap(midCheckpointRaw)
        XCTAssertEqual(midCheckpoint.status, .stopped)
        XCTAssertEqual(midCheckpoint.stages.map(\.status), [.completed, .failed, .pending])
        XCTAssertEqual(midCheckpoint.stages.map(\.iterations), [1, 1, 0])
        XCTAssertFalse(midCheckpoint.finalActionCompleted)
        let generatedBranch = try XCTUnwrap(midCheckpoint.branch)
        XCTAssertTrue(generatedBranch.hasPrefix("swag-resume-stages-"))

        // Mismatched flow name, modified stages, or conflicting branch must fail cleanly on --resume.
        let otherFlow = Flow(
            name: "other-flow", summary: "Other", stages: [FlowStage(name: "s1", prompt: "x", maxIterations: 1)])
        do {
            _ = try await runner.executeFlow(
                FlowRunRequest(directory: root, flow: otherFlow, configuration: config, dataDirectory: data, resume: true),
                harnesses: [harness])
            XCTFail("Expected mismatch flow name to throw")
        } catch {}

        var changedFlow = flow
        changedFlow.stages[2].name = "renamed"
        do {
            _ = try await runner.executeFlow(
                FlowRunRequest(directory: root, flow: changedFlow, configuration: config, dataDirectory: data, resume: true),
                harnesses: [harness])
            XCTFail("Expected changed stages to throw")
        } catch {}

        var conflictingConfig = config
        conflictingConfig.git.branch = "feature/wrong"
        do {
            _ = try await runner.executeFlow(
                FlowRunRequest(
                    directory: root, flow: flow, configuration: conflictingConfig, dataDirectory: data, resume: true),
                harnesses: [harness])
            XCTFail("Expected conflicting branch to throw")
        } catch {}

        // Resume skips s1, completes s2 and s3 on the saved branch, and squashes onto main.
        var resumedStages: [String] = []
        let secondRun = try await runner.executeFlow(
            FlowRunRequest(directory: root, flow: flow, configuration: config, dataDirectory: data, resume: true),
            harnesses: [harness], onStageStart: { stage, _, _ in resumedStages.append(stage.name) })
        XCTAssertTrue(secondRun.succeeded)
        XCTAssertEqual(resumedStages, ["s2", "s3"])
        let squash = try XCTUnwrap(secondRun.squashResult)
        XCTAssertEqual(squash.sourceBranch, generatedBranch)
        XCTAssertEqual(squash.targetBranch, "main")
        XCTAssertEqual(try workspace.git(["rev-parse", "refs/heads/main^"]), initialMain)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("s1.txt").path))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("s2.txt"), encoding: .utf8), "s2 final\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("s3.txt").path))

        let finalCheckpoint = try XCTUnwrap(try runner.flowStatus(at: root, dataDirectory: data))
        XCTAssertEqual(finalCheckpoint.status, .completed)
        XCTAssertTrue(finalCheckpoint.finalActionCompleted)
        XCTAssertEqual(finalCheckpoint.stages.map(\.status), [.completed, .completed, .completed])
        XCTAssertEqual(finalCheckpoint.stages.map(\.iterations), [1, 2, 1])

        // Resuming an already completed flow must be rejected.
        do {
            _ = try await runner.executeFlow(
                FlowRunRequest(directory: root, flow: flow, configuration: config, dataDirectory: data, resume: true),
                harnesses: [harness])
            XCTFail("Expected resuming completed flow to throw")
        } catch {}
    }

    func testFlowResumeRecoversFinalPRFailureWhileHoldingLockWithoutRerunningStages() async throws {
        let (root, data, _) = try makeRepo()
        let workspace = try Workspace(at: root)
        let bareRemote = FileManager.default.temporaryDirectory.appendingPathComponent("swag-pr-resume-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: bareRemote) }
        try FileManager.default.createDirectory(at: bareRemote, withIntermediateDirectories: true)

        let commands = CommandRunner()
        XCTAssertEqual(try commands.run("/usr/bin/env", ["git", "init", "--bare", "-q"], cwd: bareRemote).status, 0)
        XCTAssertEqual(
            try commands.run("/usr/bin/env", ["git", "remote", "add", "origin", bareRemote.path], cwd: root).status, 0)
        XCTAssertEqual(try commands.run("/usr/bin/env", ["git", "push", "-q", "-u", "origin", "main"], cwd: root).status, 0)

        final class FlakyPRProvider: PullRequestProvider {
            private struct State: Sendable {
                var publishCalls = 0
                var sawBusyLock = false
                var capturedBody: String?
            }
            let lockURL: URL
            private let state = Mutex(State())

            var sawBusyLock: Bool { state.withLock(\.sawBusyLock) }
            var capturedBody: String? { state.withLock(\.capturedBody) }

            init(lockURL: URL) { self.lockURL = lockURL }
            func check(repository: Workspace, timeout: TimeInterval) async throws {}
            func publish(
                repository: Workspace, branch: String, base: String, title: String, bodyFile: URL, timeout: TimeInterval
            ) async throws -> String {
                var isBusy = false
                do {
                    let lock = try RepositoryLock(at: lockURL)
                    lock.release()
                } catch AgentError.workspaceBusy { isBusy = true }
                let call = state.withLock {
                    if isBusy { $0.sawBusyLock = true }
                    $0.publishCalls += 1
                    return $0.publishCalls
                }
                if call == 1 { throw AgentError.message("Transient forge API outage") }
                let body = try String(contentsOf: bodyFile, encoding: .utf8)
                state.withLock { $0.capturedBody = body }
                return "https://example.invalid/org/repo/pull/99"
            }
        }

        final class OneShotHarness: HarnessAdapter {
            let name = "one-shot"
            private let runCount = Mutex(0)
            var runs: Int { runCount.withLock { $0 } }
            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd directory: URL, timeout: TimeInterval) async throws -> CommandResult {
                runCount.withLock { $0 += 1 }
                try Data("pr-change\n".utf8).write(to: directory.appendingPathComponent("app.txt"))
                return CommandResult(status: 0, output: "Updated\n\nSWIFT_AGENT_MISSION_COMPLETE\n", timedOut: false)
            }
        }

        let flow = Flow(
            name: "pr-resume", summary: "Retry PR publication on resume",
            stages: [FlowStage(name: "work", prompt: "Update app", completion: "Done", maxIterations: 1)], delivery: .git,
            onComplete: .pr)
        var config = Configuration(agent: .generic)
        config.workspace.delivery = .git
        config.git.branch = "feature/pr-resume"
        config.git.base = "main"
        config.baseline = []
        config.verification = []

        let lockURL = workspace.commonDirectory.appendingPathComponent("swag.lock")
        let provider = FlakyPRProvider(lockURL: lockURL)
        let harness = OneShotHarness()
        let runner = Runner(agent: .generic)
        runner.pullRequestProvider = provider

        do {
            _ = try await runner.executeFlow(
                FlowRunRequest(directory: root, flow: flow, configuration: config, dataDirectory: data), harnesses: [harness])
            XCTFail("Expected transient PR failure")
        } catch {}

        XCTAssertTrue(provider.sawBusyLock)
        let failedCheckpoint = try XCTUnwrap(try runner.flowStatus(at: root, dataDirectory: data))
        XCTAssertEqual(failedCheckpoint.status, .stopped)
        XCTAssertEqual(failedCheckpoint.stages.map(\.status), [.completed])
        XCTAssertFalse(failedCheckpoint.finalActionCompleted)
        XCTAssertTrue(failedCheckpoint.detail?.contains("Transient forge API outage") == true)

        var resumedStarts: [String] = []
        let resumed = try await runner.executeFlow(
            FlowRunRequest(directory: root, flow: flow, configuration: config, dataDirectory: data, resume: true),
            harnesses: [harness], onStageStart: { stage, _, _ in resumedStarts.append(stage.name) })
        XCTAssertTrue(resumed.succeeded)
        XCTAssertTrue(resumedStarts.isEmpty, "Completed stages must not re-run when resuming final delivery")
        XCTAssertEqual(harness.runs, 1)
        XCTAssertEqual(resumed.pullRequest, "https://example.invalid/org/repo/pull/99")
        XCTAssertTrue(provider.capturedBody?.contains("- work: 1 iteration(s)") == true)

        let completedCheckpoint = try XCTUnwrap(try runner.flowStatus(at: root, dataDirectory: data))
        XCTAssertEqual(completedCheckpoint.status, .completed)
        XCTAssertTrue(completedCheckpoint.finalActionCompleted)
        XCTAssertEqual(completedCheckpoint.pullRequest, "https://example.invalid/org/repo/pull/99")
    }

    func testFlowCLIHelpStatusAndResumeValidation() async throws {
        let (root, _, _) = try makeRepo()

        let runHelp = AgentCLI.commandHelpText(
            for: "run", agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
        XCTAssertTrue(runHelp.contains("--resume"))
        let flowHelp = AgentCLI.commandHelpText(
            for: "flow", agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
        XCTAssertTrue(flowHelp.contains("flow status [--format text|json]"))
        XCTAssertEqual(AgentCLI.helpTarget(for: ["flow", "status", "--help"]), "flow")

        let runner = Runner(agent: .generic)
        // flow status succeeds cleanly (text & json) even when no flow has run yet.
        try await AgentCLI.flowCommand(args: ["flow", "status"], directory: root, agent: .generic, runner: runner)
        try await AgentCLI.flowCommand(
            args: ["flow", "status", "--format", "json"], directory: root, agent: .generic, runner: runner)
        do {
            try await AgentCLI.flowCommand(
                args: ["flow", "audit", "--format", "json"], directory: root, agent: .generic, runner: runner)
            XCTFail("Expected --format json to be rejected for flow NAME")
        } catch {}

        // --resume rejects --mission and fails when no incomplete flow checkpoint exists.
        let missionResumeExit = await AgentCLI.run(
            agent: .generic, arguments: ["-C", root.path, "run", "--mission", "documentation", "--resume"])
        XCTAssertEqual(missionResumeExit, 1)

        let noCheckpointExit = await AgentCLI.run(agent: .generic, arguments: ["-C", root.path, "run", "--resume"])
        XCTAssertEqual(noCheckpointExit, 1)

        // --stage requires --flow and cannot be combined with --resume.
        let missingFlowExit = await AgentCLI.run(agent: .generic, arguments: ["-C", root.path, "run", "--stage", "refine"])
        XCTAssertEqual(missingFlowExit, 1)
        let conflictExit = await AgentCLI.run(
            agent: .generic, arguments: ["-C", root.path, "run", "--flow", "audit", "--resume", "--stage", "refine"])
        XCTAssertEqual(conflictExit, 1)
    }

    func testFlowStageSkipsEarlierStagesAndRejectsUnknownStage() async throws {
        let (root, data, _) = try makeRepo()
        let flow = Flow(
            name: "staged", summary: "Three-stage test flow",
            stages: [
                FlowStage(name: "one", prompt: "Stage one", completion: "done", maxIterations: 1),
                FlowStage(name: "two", prompt: "Stage two", completion: "done", maxIterations: 1),
                FlowStage(name: "three", prompt: "Stage three", completion: "done", maxIterations: 1),
            ], delivery: .git, onComplete: .none, origin: "file")

        final class StageRecorderHarness: HarnessAdapter {
            let name = "stage-recorder"
            private let seenPrompts = Mutex<[String]>([])
            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd directory: URL, timeout: TimeInterval) async throws -> CommandResult {
                let step = seenPrompts.withLock {
                    $0.append(prompt)
                    return $0.count
                }
                let file = directory.appendingPathComponent("app.txt")
                let existing = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                try Data((existing + "step-\(step)\n").utf8).write(to: file)
                return CommandResult(status: 0, output: "Run step \(step)\n\nSWIFT_AGENT_MISSION_COMPLETE\n", timedOut: false)
            }
        }

        var config = Configuration()
        config.workspace.delivery = .git
        config.git.branch = "feature/staged"
        config.verification = []
        let runner = Runner(agent: .generic)

        // Unknown stage fails before starting.
        do {
            _ = try await runner.executeFlow(
                FlowRunRequest(directory: root, flow: flow, configuration: config, dataDirectory: data, stage: "nonexistent"),
                harnesses: [StageRecorderHarness()])
            XCTFail("Expected unknown stage error")
        } catch { XCTAssertTrue(String(describing: error).contains("Available stages: one, two, three"), "\(error)") }

        // Starting from stage "two" skips "one" and runs "two" and "three".
        let harness = StageRecorderHarness()
        var started: [String] = []
        let result = try await runner.executeFlow(
            FlowRunRequest(directory: root, flow: flow, configuration: config, dataDirectory: data, stage: "two"),
            harnesses: [harness], onStageStart: { stage, _, _ in started.append(stage.name) })
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(started, ["two", "three"])
        XCTAssertEqual(result.stages.map(\.name), ["two", "three"])
        XCTAssertEqual(result.checkpoint?.stages.map(\.status), [.completed, .completed, .completed])
    }

    func testBundledFlowsDefaultTo25WorkIterationsAndHonorMaxFlowStageIterations() async throws {
        let (root, data, _) = try makeRepo()
        let workspace = try Workspace(at: root)

        let audit = try Flows.named("audit", workspace: workspace)
        XCTAssertEqual(audit.stages.first { $0.name == "implement" }?.maxIterations, 25)
        let planAndBuild = try Flows.named("plan-and-build", workspace: workspace)
        XCTAssertEqual(planAndBuild.stages.first { $0.name == "build" }?.maxIterations, 25)

        let flow = Flow(
            name: "budgeted", summary: "Verify stage budget override",
            stages: [
                FlowStage(name: "prep", prompt: "Prep", maxIterations: 1, allowIncomplete: true),
                FlowStage(name: "work", prompt: "Work", completion: "Done", maxIterations: 1),
            ], delivery: .git, onComplete: .none, origin: "file")

        final class CountingHarness: HarnessAdapter {
            let name = "counting-fixture"
            private let workRunCount = Mutex(0)
            var workRuns: Int { workRunCount.withLock { $0 } }
            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd directory: URL, timeout: TimeInterval) async throws -> CommandResult {
                if prompt.contains("# Mission\nPrep") {
                    try Data("prep\n".utf8).write(to: directory.appendingPathComponent("prep.txt"))
                    return CommandResult(status: 0, output: "Prep done", timedOut: false)
                }
                let count = workRunCount.withLock {
                    $0 += 1
                    return $0
                }
                try Data("work-\(count)\n".utf8).write(to: directory.appendingPathComponent("work.txt"))
                if count == 3 {
                    return CommandResult(status: 0, output: "Finish work\n\nSWIFT_AGENT_MISSION_COMPLETE\n", timedOut: false)
                }
                return CommandResult(status: 0, output: "Work iteration \(count)", timedOut: false)
            }
        }

        var config = Configuration()
        config.workspace.delivery = .git
        config.git.branch = "feature/budgeted"
        config.verification = []
        config.limits.maxFlowStageIterations = 4

        var reportedMax: [String: Int] = [:]
        let harness = CountingHarness()
        let result = try await Runner(agent: .generic).executeFlow(
            FlowRunRequest(directory: root, flow: flow, configuration: config, dataDirectory: data), harnesses: [harness],
            onStageStart: { stage, _, _ in reportedMax[stage.name] = stage.maxIterations })
        XCTAssertTrue(result.succeeded)
        // allowIncomplete stage stays capped at its configured 1; normal stage uses override 4 and finishes on iteration 3.
        XCTAssertEqual(reportedMax["prep"], 1)
        XCTAssertEqual(reportedMax["work"], 4)
        XCTAssertEqual(harness.workRuns, 3)
    }

    func testFlowStageRunnerPlanAndSuccessEvaluation() throws {
        let (root, data, _) = try makeRepo()
        let flow = Flow(
            name: "plan-unit", summary: "Stage plan helper checks",
            stages: [
                FlowStage(
                    name: "inline", prompt: "Inline body", instructions: "Stage extra", completion: "All done", mode: .io,
                    tasks: false, maxIterations: 5, harness: ["codex"], reviewer: "claude", skipChecks: true,
                    allowIncomplete: true),
                FlowStage(
                    name: "named", mission: "documentation", completion: "Docs updated", maxIterations: 2,
                    allowIncomplete: false),
            ], delivery: .git, onComplete: .none, origin: "file")

        var baseConfig = Configuration(agent: .generic)
        baseConfig.workspace.delivery = .git
        baseConfig.git.action = .pr
        baseConfig.instructions = "Base guidance"
        baseConfig.limits.maxFlowStageIterations = 10

        let request = FlowRunRequest(directory: root, flow: flow, configuration: baseConfig, dataDirectory: data)

        let firstPlan = FlowStageRunner.stagePlan(for: flow.stages[0], index: 0, request: request, baseConfig: baseConfig)
        XCTAssertEqual(firstPlan.effectiveStage.maxIterations, 5)
        XCTAssertEqual(firstPlan.runRequest.configuration?.limits.maxIterations, 5)
        XCTAssertEqual(firstPlan.runRequest.configuration?.git.action, .commit)
        XCTAssertEqual(firstPlan.runRequest.configuration?.workspace.mode, .io)
        XCTAssertEqual(firstPlan.runRequest.configuration?.executor, ["codex"])
        XCTAssertEqual(firstPlan.runRequest.configuration?.reviewer, "claude")
        XCTAssertEqual(firstPlan.runRequest.configuration?.instructions, "Base guidance\n\nStage extra")
        XCTAssertTrue(firstPlan.runRequest.skipChecks)
        XCTAssertFalse(firstPlan.runRequest.force)
        XCTAssertEqual(firstPlan.missionOverride?.name, "plan-unit:inline")
        XCTAssertEqual(firstPlan.missionOverride?.markdown, "Inline body")
        XCTAssertEqual(firstPlan.missionOverride?.completion, "All done")

        let secondPlan = FlowStageRunner.stagePlan(for: flow.stages[1], index: 1, request: request, baseConfig: baseConfig)
        XCTAssertEqual(secondPlan.effectiveStage.maxIterations, 10)
        XCTAssertTrue(secondPlan.runRequest.force)
        XCTAssertNil(secondPlan.missionOverride)
        XCTAssertEqual(secondPlan.runRequest.configuration?.mission.name, "documentation")
        XCTAssertEqual(secondPlan.runRequest.configuration?.mission.completion, "Docs updated")

        let okRecord = Record(
            id: "1", sessionID: "s", harness: "fake", repository: root.path, branch: "main", started: Date(),
            outcome: .committed)
        let failedRecord = Record(
            id: "2", sessionID: "s", harness: "fake", repository: root.path, branch: "main", started: Date(),
            outcome: .verificationFailed)

        XCTAssertTrue(
            FlowStageRunner.stageSucceeded(
                flow.stages[0], result: RunResult(sessionID: "s", records: [okRecord], stopReason: .iterationLimit)))
        XCTAssertFalse(
            FlowStageRunner.stageSucceeded(
                flow.stages[0], result: RunResult(sessionID: "s", records: [failedRecord], stopReason: .iterationLimit)))
        XCTAssertFalse(
            FlowStageRunner.stageSucceeded(
                flow.stages[1], result: RunResult(sessionID: "s", records: [okRecord], stopReason: .iterationLimit)))
        XCTAssertTrue(
            FlowStageRunner.stageSucceeded(
                flow.stages[1], result: RunResult(sessionID: "s", records: [okRecord], stopReason: .missionCompleted)))
    }

    func testFlowCheckpointLoaderAndPushFinalAction() async throws {
        let (root, data, _) = try makeRepo()
        let bareRemote = FileManager.default.temporaryDirectory.appendingPathComponent("swag-flow-push-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: bareRemote) }
        try FileManager.default.createDirectory(at: bareRemote, withIntermediateDirectories: true)

        let commands = CommandRunner()
        XCTAssertEqual(try commands.run("/usr/bin/env", ["git", "init", "--bare", "-q"], cwd: bareRemote).status, 0)
        XCTAssertEqual(
            try commands.run("/usr/bin/env", ["git", "remote", "add", "origin", bareRemote.path], cwd: root).status, 0)

        let flow = Flow(
            name: "push-only", summary: "Verify final push action via FlowFinalizer",
            stages: [FlowStage(name: "work", prompt: "Update file", completion: "Done", maxIterations: 1)], delivery: .git,
            onComplete: .push)

        final class PushHarness: HarnessAdapter {
            let name = "push-harness"
            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd directory: URL, timeout: TimeInterval) async throws -> CommandResult {
                try Data("pushed-content\n".utf8).write(to: directory.appendingPathComponent("app.txt"))
                return CommandResult(status: 0, output: "Done\n\nSWIFT_AGENT_MISSION_COMPLETE\n", timedOut: false)
            }
        }

        var config = Configuration(agent: .generic)
        config.workspace.delivery = .git
        config.git.branch = "feature/flow-push"
        config.baseline = []
        config.verification = []

        // Loader rejects --resume when no checkpoint exists.
        let workspace = try await Workspace.open(at: root)
        let store = try await StateStore.openAsync(repository: workspace, dataDirectory: data, agent: .generic)
        let loader = FlowCheckpointLoader(agent: .generic, pullRequests: PullRequests())
        do {
            _ = try await loader.load(
                request: FlowRunRequest(directory: root, flow: flow, configuration: config, dataDirectory: data, resume: true),
                repository: workspace, store: store)
            XCTFail("Expected missing checkpoint error")
        } catch { XCTAssertTrue(String(describing: error).contains("No flow checkpoint found"), "\(error)") }

        let result = try await Runner(agent: .generic).executeFlow(
            FlowRunRequest(directory: root, flow: flow, configuration: config, dataDirectory: data), harnesses: [PushHarness()])
        XCTAssertTrue(result.succeeded)
        XCTAssertNil(result.squashResult)
        XCTAssertNil(result.pullRequest)
        XCTAssertEqual(result.checkpoint?.status, .completed)
        XCTAssertEqual(result.checkpoint?.finalActionCompleted, true)

        let localSHA = try workspace.git(["rev-parse", "refs/heads/feature/flow-push"])
        let remoteSHA = try commands.run(
            "/usr/bin/env", ["git", "--git-dir=" + bareRemote.path, "rev-parse", "refs/heads/feature/flow-push"], cwd: root
        ).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(remoteSHA, localSHA)
    }
}
