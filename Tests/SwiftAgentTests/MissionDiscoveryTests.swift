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
        XCTAssertNil(translation.completionCriteria)
        XCTAssertEqual(try Missions.named("personal", workspace: workspace, userDirectory: user).origin, "user")
        XCTAssertEqual(try Missions.named("documentation", workspace: workspace, userDirectory: user).origin, "bundled")
        var config = Configuration()
        config.mission.name = "translation"
        let resolved = try config.resolvedMission(workspace: workspace)
        XCTAssertEqual(resolved.markdown, "Local translation")
        XCTAssertEqual(resolved.origin, "workspace")
        XCTAssertEqual(
            resolved.sourcePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
            local.appendingPathComponent("translation.md").resolvingSymlinksInPath().path)
        XCTAssertNil(resolved.completionCriteria)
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
            completionCriteria: "All work is reviewed")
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
        XCTAssertEqual(embedded.completionCriteria, "All work is reviewed")
        config.mission.completionCriteria = nil
        XCTAssertNil(try config.resolvedMission(workspace: workspace, agent: agent).completionCriteria)
        config.mission.name = "release-notes"
        XCTAssertNotNil(try config.resolvedMission(workspace: workspace, agent: agent).completionCriteria)
        try write("custom.md", "Custom finite assignment")
        config.mission.prompt = "custom.md"
        let custom = try config.resolvedMission(workspace: workspace, agent: agent)
        XCTAssertEqual(custom.origin, "prompt")
        XCTAssertNil(custom.completionCriteria)
        config.mission.completionCriteria = "Custom acceptance"
        XCTAssertEqual(try config.resolvedMission(workspace: workspace, agent: agent).completionCriteria, "Custom acceptance")
    }

    func testInvalidFilesAndTraversalFail() throws {
        let local = checkout.appendingPathComponent("missions")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try Data("  ".utf8).write(to: local.appendingPathComponent("blank.md"))
        XCTAssertThrowsError(try Missions.discover(workspace: Workspace(at: checkout)))
        XCTAssertThrowsError(try Missions.named("../escape", workspace: Workspace(at: checkout)))
    }
}
