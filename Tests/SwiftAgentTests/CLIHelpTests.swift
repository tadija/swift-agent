import XCTest
import SwiftAgent
@testable import SwiftAgentCLI

final class CLIHelpTests: XCTestCase {
    func testGenericHelpIncludesMissionsAndScaffolding() {
        let text = AgentCLI.helpText(agent: .generic, sourceUpdateEnabled: true,
                                     scaffoldingEnabled: true, help: CLIHelp())
        XCTAssertTrue(text.contains("swift-agent run --mission documentation --count 3"))
        XCTAssertTrue(text.contains("agent package with init NAME"))
        XCTAssertTrue(text.contains("update           Update"))
    }

    func testProductCopyKeepsSharedOptionsAndProductDefaults() {
        let agent = AgentDefinition(name: "Boy Scout Agent", executableName: "bsa",
                                    defaultMode: .git, defaultBranch: "bsa")
        let text = AgentCLI.helpText(agent: agent, sourceUpdateEnabled: false,
            scaffoldingEnabled: false, help: CLIHelp(summary: "Small improvements.",
                examples: ["bsa run"], documentationURL: "https://example.com/bsa"))
        XCTAssertTrue(text.contains("Boy Scout Agent — Small improvements."))
        XCTAssertTrue(text.contains("Examples:\n  bsa run\n"))
        XCTAssertTrue(text.contains("Docs: https://example.com/bsa"))
        XCTAssertTrue(text.contains("local or git (default: git)"))
        XCTAssertTrue(text.contains("--completion-criteria TEXT"))
        XCTAssertFalse(text.contains("bsa run --mission documentation"))
        XCTAssertFalse(text.contains("agent package with init NAME"))
        XCTAssertFalse(text.contains("update           Update"))
    }
}
