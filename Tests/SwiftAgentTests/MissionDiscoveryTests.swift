import XCTest
@testable import SwiftAgentKit

final class MissionDiscoveryTests: RepositoryTestCase {
    func testDirectoryVariantsAndAmbiguity() throws {
        let workspace = try Workspace(at: checkout)
        for name in ["MISSIONS", ".missions", ".MiSsIoNs"] {
            let directory = checkout.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try write(name + "/personal.md", "Variant mission")
            let mission = try Missions.named("personal", workspace: workspace)
            XCTAssertEqual(mission.markdown, "Variant mission")
            XCTAssertTrue(mission.sourcePath?.contains(name + "/personal.md") == true)
            try FileManager.default.removeItem(at: directory)
        }
        for name in ["missions", ".MISSIONS"] {
            try FileManager.default.createDirectory(
                at: checkout.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        XCTAssertThrowsError(try Missions.discover(workspace: workspace)) { error in
            XCTAssertTrue(String(describing: error).contains("Ambiguous workspace missions"))
        }
    }

    func testWorkspaceUserAndBundledPrecedence() throws {
        let workspace = try Workspace(at: checkout)
        let user = temporary.appendingPathComponent("missions")
        let local = checkout.appendingPathComponent("missions")
        for directory in [user, local] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data("User translation".utf8).write(to: user.appendingPathComponent("translation.md"))
        try Data("Local translation".utf8).write(to: local.appendingPathComponent("translation.md"))
        try Data("Personal mission".utf8).write(to: user.appendingPathComponent("personal.md"))
        let missions = try Missions.discover(workspace: workspace, userDirectory: user)
        XCTAssertEqual(missions.map(\.name), missions.map(\.name).sorted())
        XCTAssertEqual(missions.filter { $0.name == "translation" }.count, 1)
        let translation = try Missions.named("translation", workspace: workspace, userDirectory: user)
        XCTAssertEqual(translation.origin, "workspace")
        XCTAssertEqual(translation.markdown, "Local translation")
        XCTAssertNil(translation.completion)
        XCTAssertEqual(try Missions.named("personal", workspace: workspace, userDirectory: user).origin, "user")
        XCTAssertEqual(try Missions.named("documentation", workspace: workspace, userDirectory: user).origin, "bundled")
        let boyScout = try Missions.named("boy-scout", workspace: workspace, userDirectory: user)
        XCTAssertEqual(boyScout.origin, "bundled")
        XCTAssertTrue(boyScout.markdown.contains("Leave the codebase a little better than you found it."))
        XCTAssertNil(boyScout.completion)
        var config = Configuration()
        config.mission.name = "translation"
        let resolved = try config.resolvedMission(workspace: workspace)
        XCTAssertEqual(resolved.markdown, "Local translation")
        XCTAssertEqual(resolved.origin, "workspace")
        XCTAssertEqual(
            resolved.sourcePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
            local.appendingPathComponent("translation.md").resolvingSymlinksInPath().path)
        XCTAssertNil(resolved.completion)
        XCTAssertEqual(config.mission.name, "translation")
        let product = AgentDefinition(name: "Other Agent", executableName: "other-agent")
        XCTAssertEqual(try Missions.named("translation", workspace: workspace, agent: product).origin, "workspace")
        try write("explicit.md", "Explicit mission")
        config.mission.prompt = "explicit.md"
        XCTAssertEqual(try config.mission(workspace: workspace), "Explicit mission")
    }

    func testResolutionKeepsRuntimeCriteriaAndEmbeddedDefaultsSeparate() throws {
        let workspace = try Workspace(at: checkout)
        let agent = AgentDefinition(
            name: "Finite Agent", executableName: "finite-agent", mission: "Finish the assignment",
            completion: "All work is reviewed")
        var config = Configuration(agent: agent)
        let embedded = try config.resolvedMission(workspace: workspace, agent: agent)
        XCTAssertEqual(embedded.origin, "embedded")
        let directory = checkout.appendingPathComponent("missions")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try write("missions/documentation.md", "Discovered assignment")
        XCTAssertEqual(try config.resolvedMission(workspace: workspace, agent: agent).markdown, agent.mission)
        config.mission.name = "documentation"
        XCTAssertEqual(try config.resolvedMission(workspace: workspace, agent: agent).markdown, "Discovered assignment")
        config.mission.name = nil
        XCTAssertEqual(embedded.completion, "All work is reviewed")
        config.mission.completion = nil
        XCTAssertNil(try config.resolvedMission(workspace: workspace, agent: agent).completion)
        config.mission.name = "release-notes"
        XCTAssertNotNil(try config.resolvedMission(workspace: workspace, agent: agent).completion)
        try write("custom.md", "Custom finite assignment")
        config.mission.prompt = "custom.md"
        let custom = try config.resolvedMission(workspace: workspace, agent: agent)
        XCTAssertEqual(custom.origin, "prompt")
        XCTAssertNil(custom.completion)
        config.mission.completion = "Custom acceptance"
        XCTAssertEqual(try config.resolvedMission(workspace: workspace, agent: agent).completion, "Custom acceptance")
    }

    func testInvalidFilesAndTraversalFail() throws {
        let local = checkout.appendingPathComponent("missions")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try Data("  ".utf8).write(to: local.appendingPathComponent("blank.md"))
        XCTAssertThrowsError(try Missions.discover(workspace: Workspace(at: checkout)))
        XCTAssertThrowsError(try Missions.named("../escape", workspace: Workspace(at: checkout)))
    }

    func testMissionFrontmatterParsesSummaryCriteriaModeAndRejectsUnknownKeys() throws {
        let workspace = try Workspace(at: checkout)
        let local = checkout.appendingPathComponent("missions")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let validFrontmatter = """
            ---
            summary: "Audit error handling"
            completion: All error paths are covered by unit tests.
            mode: standard
            ---

            # Audit

            Inspect error paths and add missing unit tests.
            """
        try Data(validFrontmatter.utf8).write(to: local.appendingPathComponent("audit.md"))
        let mission = try Missions.named("audit", workspace: workspace)
        XCTAssertEqual(mission.summary, "Audit error handling")
        XCTAssertEqual(mission.completion, "All error paths are covered by unit tests.")
        XCTAssertEqual(mission.mode, .standard)
        XCTAssertEqual(mission.markdown, "# Audit\n\nInspect error paths and add missing unit tests.")

        // Explicit mission prompt paths also parse frontmatter and allow runtime criteria override.
        try write("custom-frontmatter.md", validFrontmatter)
        var config = Configuration()
        config.mission.prompt = "custom-frontmatter.md"
        let resolved = try config.resolvedMission(workspace: workspace)
        XCTAssertEqual(resolved.summary, "Audit error handling")
        XCTAssertEqual(resolved.completion, "All error paths are covered by unit tests.")
        config.mission.completion = "Runtime override"
        XCTAssertEqual(try config.resolvedMission(workspace: workspace).completion, "Runtime override")

        // Unknown keys and empty bodies are rejected.
        try Data("---\nunknownKey: value\n---\nBody\n".utf8).write(to: local.appendingPathComponent("bad.md"))
        XCTAssertThrowsError(try Missions.discover(workspace: workspace))
        try FileManager.default.removeItem(at: local.appendingPathComponent("bad.md"))
        try Data("---\nsummary: Only header\n---\n   \n".utf8).write(to: local.appendingPathComponent("empty-body.md"))
        XCTAssertThrowsError(try Missions.discover(workspace: workspace))
    }

    func testMissionFrontmatterModeAppliesDuringExecution() async throws {
        let local = checkout.appendingPathComponent("missions")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent("input"), withIntermediateDirectories: true)
        try write("input/source.txt", "hello")
        let ioMission = """
            ---
            summary: Extract artifact
            mode: io
            completion: output/result.txt exists
            ---

            Write output/result.txt from input/source.txt.
            """
        try Data(ioMission.utf8).write(to: local.appendingPathComponent("extract.md"))
        var config = Configuration(agent: .testAgent)
        config.workspace.delivery = .local
        config.mission.name = "extract"
        config.verification = []
        let renderedPrompt = try Runner(agent: .testAgent).prompt(at: checkout, configuration: config)
        XCTAssertTrue(renderedPrompt.contains("input") && renderedPrompt.contains("output"))
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                let source = try String(contentsOf: cwd.appendingPathComponent("input/source.txt"), encoding: .utf8)
                try self.write("output/result.txt", source.uppercased() + "\n", at: cwd)
                return CommandResult(status: 0, output: "Extract result\nSWIFT_AGENT_MISSION_COMPLETE", timedOut: false)
            }, dataDirectory: data)
        XCTAssertEqual(record.mode, .io)
        XCTAssertEqual(record.outcome, .completed, record.detail ?? "")
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("output/result.txt"), encoding: .utf8), "HELLO\n")
    }

    func testBundledIOMissionsAutoSelectIOMode() throws {
        let workspace = try Workspace(at: checkout)
        for name in ["release-notes", "translation", "data-extraction"] {
            let mission = try Missions.named(name, workspace: workspace)
            XCTAssertEqual(mission.mode, .io, name)
            var config = Configuration()
            config.mission.name = name
            let prompt = try Runner().prompt(at: checkout, configuration: config)
            XCTAssertTrue(prompt.contains("Only output artifacts are delivered"), name)
        }
        for name in ["audit", "boy-scout", "documentation", "code-review", "planning"] {
            let mission = try Missions.named(name, workspace: workspace)
            XCTAssertNil(mission.mode, name)
        }
        XCTAssertThrowsError(try Missions.named("tasks", workspace: workspace))
    }
}
