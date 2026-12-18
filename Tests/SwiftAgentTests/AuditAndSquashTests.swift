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
}
