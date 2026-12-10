import XCTest
@testable import SwiftAgentKit

final class CLIHelpTests: XCTestCase {
    func testGenericHelpIncludesMissionsAndScaffolding() {
        let text = AgentCLI.helpText(agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
        XCTAssertTrue(text.contains("swag run --mission documentation --count 3"))
        XCTAssertTrue(text.contains("agent package with init NAME"))
        XCTAssertTrue(text.contains("mission list|NAME"))
        XCTAssertTrue(text.contains("harness          List built-in harness availability"))
        XCTAssertTrue(text.contains("swag mission documentation"))
        XCTAssertTrue(text.contains("update           Update"))
    }

    func testOptionalOverviewUsesProductCopyAndAvailableCommands() {
        let agent = AgentDefinition(name: "Scout", executableName: "scout")
        XCTAssertNil(AgentCLI.overviewText(agent: agent, sourceUpdateEnabled: false, help: CLIHelp()))
        let help = CLIHelp(
            summary: "Small improvements.", examples: ["scout run"], documentationURL: "https://example.com",
            overview: "Improve the workspace.")
        let text = AgentCLI.overviewText(agent: agent, sourceUpdateEnabled: false, help: help)!
        XCTAssertTrue(text.contains("Improve the workspace."))
        XCTAssertTrue(text.contains("Examples:\n  scout run"))
        XCTAssertTrue(text.contains("scout run --help"))
        XCTAssertFalse(text.contains("scout update"))
        XCTAssertTrue(AgentCLI.overviewText(agent: agent, sourceUpdateEnabled: true, help: help)!.contains("scout update"))
        XCTAssertTrue(
            AgentCLI.helpText(agent: agent, sourceUpdateEnabled: false, scaffoldingEnabled: false, help: help).contains(
                "Run options:"))
    }

    func testProductCopyKeepsSharedOptionsAndProductDefaults() {
        let agent = AgentDefinition(
            name: "Example Agent", executableName: "example-agent", delivery: .git, gitBranch: "example-agent")
        let text = AgentCLI.helpText(
            agent: agent, sourceUpdateEnabled: false, scaffoldingEnabled: false,
            help: CLIHelp(
                summary: "Small improvements.", examples: ["example-agent run"],
                documentationURL: "https://example.com/example-agent"))
        XCTAssertTrue(text.contains("Example Agent — Small improvements."))
        XCTAssertTrue(text.contains("Examples:\n  example-agent run\n"))
        XCTAssertTrue(text.contains("Docs: https://example.com/example-agent"))
        XCTAssertTrue(text.contains("local or git (default: git)"))
        XCTAssertTrue(text.contains("--completion-criteria TEXT"))
        XCTAssertFalse(text.contains("example-agent run --mission documentation"))
        XCTAssertFalse(text.contains("agent package with init NAME"))
        XCTAssertFalse(text.contains("update           Update"))
    }

    func testStructuredFormatDetectionHandlesFlagsAndOptionValues() {
        XCTAssertTrue(AgentCLI.detectStructuredFormat(in: ["run", "--yolo", "--format", "jsonl"]))
        XCTAssertFalse(AgentCLI.detectStructuredFormat(in: ["run", "--instructions", "--format", "--format", "human"]))
        XCTAssertTrue(
            AgentCLI.detectStructuredFormat(in: ["run", "--instructions", "jsonl", "--skip-checks", "--format", "jsonl"]))
    }

    func testTaskHelpIncludesTaskSubcommands() {
        let text = AgentCLI.helpText(agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
        XCTAssertTrue(text.contains("task list|add|retry|skip"))
        XCTAssertTrue(text.contains("Task subcommands:"))
        XCTAssertTrue(text.contains("Doctor options:"))
        XCTAssertTrue(text.contains("History options:"))
        XCTAssertTrue(text.contains("Init options:"))
        XCTAssertTrue(text.contains("--preset NAME"))
        XCTAssertTrue(text.contains("--prune N"))
    }
}
