import XCTest
@testable import SwiftAgentKit

final class TemplateTests: XCTestCase {
    func testOverridesValidateNamesAndRenderValuesLiterally() async throws {
        XCTAssertThrowsError(try TemplateCatalog(overrides: ["missing.template": "text"]))
        XCTAssertThrowsError(try TemplateCatalog(overrides: ["planner.standard": " "]))
        XCTAssertThrowsError(try TemplateCatalog(overrides: ["planner.tasks": "{{missing}}"]))
        let catalog = try TemplateCatalog(overrides: ["planner.tasks": "Queue: {{tasks_path}}"])
        XCTAssertEqual(try catalog.render("planner.tasks", values: ["tasks_path": "{{mission}}"]), "Queue: {{mission}}")
        XCTAssertThrowsError(try catalog.render("planner.tasks"))
        XCTAssertThrowsError(try catalog.template("missing.template"))
        XCTAssertEqual(
            try catalog.template("missions.documentation"), try TemplateCatalog.bundled.template("missions.documentation"))
    }

    func testProjectMarkdownUsesProductCatalog() async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let templates = try TemplateCatalog(overrides: [
            "projects.mission": "# Custom product mission", "projects.readme": "# {{identifier}}\nSource: {{source}}",
        ])
        let destination = try AgentProject.generate(
            identifier: "example-agent", at: temporary.appendingPathComponent("example"), dependencyVersion: "0.3.0",
            templates: templates)
        XCTAssertEqual(
            try String(contentsOf: destination.appendingPathComponent("Sources/example-agent/prompt.md"), encoding: .utf8),
            "# Custom product mission\n")
        XCTAssertEqual(
            try String(contentsOf: destination.appendingPathComponent("README.md"), encoding: .utf8),
            "# example-agent\nSource: Sources/example-agent\n")
    }

    func testCatalogMatchesCanonicalMarkdownSourcesExactly() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/SwiftAgentKit/Templates")
        for id in TemplateCatalog.identifiers {
            let components = id.split(separator: ".").map(String.init)
            let directory = components[0].prefix(1).uppercased() + components[0].dropFirst()
            let file = root.appendingPathComponent(directory).appendingPathComponent(components[1] + ".md")
            XCTAssertEqual(try TemplateCatalog.bundled.template(id), try String(contentsOf: file, encoding: .utf8), id)
        }
    }
}

final class ProductTemplateTests: RepositoryTestCase {
    func testMissionAndReportOverridesKeepFilesystemPrecedence() async throws {
        let catalog = try TemplateCatalog(overrides: [
            "missions.documentation": "# Product documentation", "tasks.report": "Product {{task_id}}",
            "tasks.summary": "Queue: {{pending}}",
        ])
        let agent = AgentDefinition(name: "Product", executableName: "fixture", templates: catalog)
        let workspace = try Workspace(at: checkout)
        XCTAssertEqual(
            try Missions.named("documentation", workspace: workspace, agent: agent).markdown, "# Product documentation")
        XCTAssertEqual(try Missions.named("documentation", workspace: workspace, agent: agent).origin, "product")
        try FileManager.default.createDirectory(
            at: checkout.appendingPathComponent("missions"), withIntermediateDirectories: true)
        try write("missions/documentation.md", "# Workspace documentation")
        XCTAssertEqual(
            try Missions.named("documentation", workspace: workspace, agent: agent).markdown, "# Workspace documentation")

        let queue = try TaskQueue(workspace: workspace, path: "assignments", templates: catalog)
        defer { queue.lock.release() }
        XCTAssertEqual(try TaskReportTemplate(root: queue.root, templates: catalog).render(["task_id": "one"]), "Product one")
        try write("task-report-template.md", "Local {{task_id}}", at: queue.root)
        XCTAssertEqual(try TaskReportTemplate(root: queue.root, templates: catalog).render(["task_id": "one"]), "Local one")
        try queue.summary()
        XCTAssertEqual(
            try String(contentsOf: queue.root.appendingPathComponent("tasks-report.md"), encoding: .utf8), "Queue: 0\n")
    }

    func testProductPlannerAndReviewerTemplatesReachExecution() async throws {
        let catalog = try TemplateCatalog(overrides: [
            "planner.standard": "Product executor rules", "reviewer.prompt": "Product review: {{mission}}",
        ])
        let agent = AgentDefinition(name: "Product", executableName: "fixture", mission: "Fixture mission", templates: catalog)
        var config = Configuration(agent: agent)
        config.verification = []
        let expectedReviewPrompt = "Product review: Fixture mission\n" + Planner.completionContext(config)
        let record = try await Runner(agent: agent).run(
            at: checkout, configuration: config,
            harness: TemplateHarness { prompt, cwd in
                XCTAssertTrue(prompt.contains("Product executor rules"))
                try Data("after\n".utf8).write(to: cwd.appendingPathComponent("value.txt"))
                return CommandResult(status: 0, output: "Correct the value fixture", timedOut: false)
            }, dataDirectory: data,
            reviewer: TemplateHarness { prompt, _ in
                XCTAssertEqual(prompt, expectedReviewPrompt)
                return CommandResult(status: 0, output: #"{"accepted":true,"reason":"Reviewed"}"#, timedOut: false)
            })
        XCTAssertEqual(record.outcome, .changed, record.detail ?? "")
        XCTAssertEqual(record.review?.outcome, "accepted")
    }
}

private struct TemplateHarness: HarnessAdapter {
    let name = "template-fixture"
    let action: @Sendable (String, URL) throws -> CommandResult
    func detect(in directory: URL) async throws {}
    func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult { try action(prompt, cwd) }
}
