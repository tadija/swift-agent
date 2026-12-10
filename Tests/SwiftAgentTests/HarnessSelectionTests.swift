import XCTest
@testable import SwiftAgentKit

final class HarnessSelectionTests: XCTestCase {
    func testBuiltInArgumentMappingsAndDetectionContracts() throws {
        for yolo in [false, true] {
            let expected: [(String, [String])] = [
                (
                    "codex",
                    (yolo
                        ? ["codex", "exec", "--dangerously-bypass-approvals-and-sandbox"]
                        : ["codex", "--ask-for-approval", "never", "exec", "--sandbox", "workspace-write"]) + [
                            "--cd", "{cwd}", "--output-last-message", "{output}", "{prompt}",
                        ]
                ),
                (
                    "claude",
                    ["claude", "--print"] + (yolo ? ["--dangerously-skip-permissions"] : ["--permission-mode", "acceptEdits"])
                        + ["{prompt}"]
                ), ("pi", ["pi", "--print", "--no-session"] + (yolo ? ["--approve"] : []) + ["{prompt}"]),
                ("opencode", ["opencode", "run"] + (yolo ? ["--auto"] : []) + ["{prompt}"]),
                ("gemini", ["gemini", "--approval-mode", yolo ? "yolo" : "auto_edit", "--prompt", "{prompt}"]),
                (
                    "agy",
                    ["agy"] + (yolo ? ["--dangerously-skip-permissions"] : ["--mode", "accept-edits"]) + [
                        "--print", "{prompt}",
                    ]
                ),
                (
                    "copilot",
                    ["copilot", "--silent"] + (yolo ? ["--yolo"] : ["--allow-tool", "write"]) + ["--prompt", "{prompt}"]
                ),
            ]
            var configuration = Configuration(agent: .testAgent)
            configuration.harness.ollama.model = "fixture-model"
            configuration.harness.ollama.host = "http://192.0.2.1:11434"
            let adapters = Harnesses.builtins(yolo: yolo, configuration: configuration)
            XCTAssertEqual(adapters.map(\.name), expected.map(\.0) + ["ollama"])
            for (name, arguments) in expected {
                configuration.harness.name = name
                let selected = try Harnesses.select(
                    configuration: configuration, directory: FileManager.default.temporaryDirectory, yolo: yolo)
                let adapter = try XCTUnwrap(selected as? CommandAdapter)
                XCTAssertEqual(adapter.arguments, arguments, "\(name), yolo=\(yolo)")
                XCTAssertEqual(adapter.capturesFinalMessage, name == "codex")
                if name == "codex" {
                    XCTAssertEqual(adapter.helpArguments, ["codex", "--ask-for-approval", "never", "exec", "--help"])
                } else if name == "opencode" {
                    XCTAssertEqual(adapter.helpArguments, ["opencode", "run", "--help"])
                }
            }
            configuration.harness.name = "ollama"
            let selected = try XCTUnwrap(
                try Harnesses.select(
                    configuration: configuration, directory: FileManager.default.temporaryDirectory, yolo: yolo)
                    as? OllamaAdapter)
            XCTAssertEqual(selected.configuration.harness.ollama.model, "fixture-model")
            XCTAssertEqual(selected.configuration.harness.ollama.host, "http://192.0.2.1:11434")
        }
    }

    func testCustomSelectionAndInvalidCommandsDoNotLaunchProcesses() throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.harness.name = "custom"
        let directory = FileManager.default.temporaryDirectory
        for command in [
            nil, [], [""], ["-flag", "{prompt}"], ["ENV=value", "{prompt}"], ["relative/tool", "{prompt}"],
            ["tool", "missing prompt"],
        ] as [[String]?] {
            configuration.harness.customCommand = command
            XCTAssertThrowsError(try Harnesses.select(configuration: configuration, directory: directory))
        }
        for executable in ["fixture-command", "/nonexistent/fixture-command"] {
            configuration.harness.customCommand = [executable, "{cwd}", "prefix:{prompt}"]
            let adapter = try XCTUnwrap(
                try Harnesses.select(configuration: configuration, directory: directory) as? CommandAdapter)
            XCTAssertEqual(adapter.arguments, configuration.harness.customCommand)
            XCTAssertThrowsError(try adapter.detect(in: directory))
            XCTAssertThrowsError(try Harnesses.select(configuration: configuration, directory: directory, yolo: true))
        }
        configuration.harness.name = "unknown-fixture"
        XCTAssertThrowsError(try Harnesses.select(configuration: configuration, directory: directory))

        configuration.harness.name = "openai"
        configuration.harness.openai.model = "gpt-test"
        configuration.harness.openai.baseURL = "http://127.0.0.1:8080/v1"
        let openAI = try XCTUnwrap(try Harnesses.select(configuration: configuration, directory: directory) as? OpenAIAdapter)
        XCTAssertEqual(openAI.configuration.harness.openai.model, "gpt-test")
        XCTAssertThrowsError(try Harnesses.select(configuration: configuration, directory: directory, yolo: true))
    }
}
