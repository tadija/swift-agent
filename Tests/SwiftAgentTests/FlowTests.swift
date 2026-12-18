import Foundation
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

        final class AuditFlowHarness: HarnessAdapter, @unchecked Sendable {
            let name = "flow-fixture"
            var implementCount = 0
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
                    implementCount += 1
                    if implementCount == 1 {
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
                    name: "first", prompt: "Never claim complete", completionCriteria: "Done", maxIterations: 1,
                    allowIncomplete: false), FlowStage(name: "second", prompt: "Should not run", maxIterations: 1),
            ], delivery: .git, onComplete: .squash)

        final class NeverCompleteHarness: HarnessAdapter, @unchecked Sendable {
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
                FlowStage(name: "second", prompt: "Stage two", completionCriteria: "Done", maxIterations: 1),
            ], delivery: .git, onComplete: .squash)

        final class TwoStageHarness: HarnessAdapter, @unchecked Sendable {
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
        XCTAssertEqual(Set(topProps.keys), ["name", "summary", "delivery", "onComplete", "deleteBranchOnSquash", "stages"])
        let stagesSchema = try XCTUnwrap(topProps["stages"] as? [String: Any])
        let stageItems = try XCTUnwrap(stagesSchema["items"] as? [String: Any])
        let stageProps = try XCTUnwrap(stageItems["properties"] as? [String: Any])
        XCTAssertEqual(
            Set(stageProps.keys),
            [
                "name", "mission", "prompt", "instructions", "completionCriteria", "mode", "maxIterations", "harness",
                "reviewer", "skipChecks", "allowIncomplete",
            ])
    }
}
