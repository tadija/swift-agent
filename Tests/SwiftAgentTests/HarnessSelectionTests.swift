import XCTest
@testable import SwiftAgentKit

final class HarnessSelectionTests: XCTestCase {
    func testBuiltInArgumentMappingsAndDetectionContracts() async throws {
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
                (
                    "agy",
                    ["agy"] + (yolo ? ["--dangerously-skip-permissions"] : ["--mode", "accept-edits"]) + [
                        "--output-format", "stream-json", "--print", "{prompt}",
                    ]
                ),
                (
                    "copilot",
                    ["copilot", "--silent"] + (yolo ? ["--yolo"] : ["--allow-tool", "write"]) + ["--prompt", "{prompt}"]
                ),
            ]
            var configuration = Configuration(agent: .testAgent)
            configuration.providers.ollama.model = "fixture-model"
            configuration.providers.ollama.host = "http://192.0.2.1:11434"
            let adapters = Harnesses.builtins(yolo: yolo, configuration: configuration)
            XCTAssertEqual(adapters.map(\.name), expected.map(\.0) + ["ollama"])
            for (name, arguments) in expected {
                configuration.executor = [name]
                let selected = try await Harnesses.select(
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
            configuration.executor = ["ollama"]
            let rawOllama = try await Harnesses.select(
                configuration: configuration, directory: FileManager.default.temporaryDirectory, yolo: yolo)
            let selected = try XCTUnwrap(rawOllama as? OllamaAdapter)
            XCTAssertEqual(selected.configuration.providers.ollama.model, "fixture-model")
            XCTAssertEqual(selected.configuration.providers.ollama.host, "http://192.0.2.1:11434")
        }
    }

    func testCustomSelectionAndInvalidCommandsDoNotLaunchProcesses() async throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.executor = ["my-tool"]
        let directory = FileManager.default.temporaryDirectory
        for command in [
            nil, [], [""], ["-flag", "{prompt}"], ["ENV=value", "{prompt}"], ["relative/tool", "{prompt}"],
            ["tool", "missing prompt"],
        ] as [[String]?] {
            configuration.tools = command.map { ["my-tool": $0] } ?? [:]
            await assertThrowsAsync { try await Harnesses.select(configuration: configuration, directory: directory) }
        }
        for executable in ["fixture-command", "/nonexistent/fixture-command"] {
            configuration.tools = ["my-tool": [executable, "{cwd}", "prefix:{prompt}"]]
            let rawAdapter = try await Harnesses.select(configuration: configuration, directory: directory)
            let adapter = try XCTUnwrap(rawAdapter as? CommandAdapter)
            XCTAssertEqual(adapter.name, "my-tool")
            XCTAssertEqual(adapter.arguments, configuration.tools["my-tool"])
            await assertThrowsAsync { try await adapter.detect(in: directory) }
            await assertThrowsAsync {
                try await Harnesses.select(configuration: configuration, directory: directory, yolo: true)
            }
        }
        XCTAssertTrue(Harnesses.inspectable(configuration: configuration).map(\.name).contains("my-tool"))
        configuration.tools = ["file-tool": ["/bin/cat", "{prompt_file}"], "stdin-tool": ["/bin/cat", "{stdin}"]]
        configuration.executor = ["file-tool", "stdin-tool"]
        let selectedCustom = try await Harnesses.selectAll(configuration: configuration, directory: directory)
        XCTAssertEqual(selectedCustom.map(\.name), ["file-tool", "stdin-tool"])
        configuration.tools = [:]
        configuration.executor = ["unknown-fixture"]
        await assertThrowsAsync { try await Harnesses.select(configuration: configuration, directory: directory) }

        configuration.executor = ["openai"]
        configuration.providers.openai.model = "gpt-test"
        configuration.providers.openai.baseURL = "http://127.0.0.1:8080/v1"
        let rawOpenAI = try await Harnesses.select(configuration: configuration, directory: directory)
        let openAI = try XCTUnwrap(rawOpenAI as? OpenAIAdapter)
        XCTAssertEqual(openAI.configuration.providers.openai.model, "gpt-test")
        await assertThrowsAsync { try await Harnesses.select(configuration: configuration, directory: directory, yolo: true) }
        XCTAssertTrue(Harnesses.inspectable(configuration: configuration).map(\.name).contains("openai"))

        do {
            try await OllamaAdapter(configuration: Configuration()).detect(in: directory)
            XCTFail("Expected missing ollama model error")
        } catch {
            XCTAssertTrue(String(describing: error).contains("providers.ollama.model"))
            XCTAssertFalse(String(describing: error).contains("harness.ollama.model"))
        }
        do {
            try await OpenAIAdapter(configuration: Configuration()).detect(in: directory)
            XCTFail("Expected missing openai model error")
        } catch {
            XCTAssertTrue(String(describing: error).contains("providers.openai.model"))
            XCTAssertFalse(String(describing: error).contains("harness.openai.model"))
        }

        configuration.executor = ["anthropic"]
        configuration.providers.anthropic.model = "claude-test"
        configuration.providers.anthropic.baseURL = "http://127.0.0.1:8080/v1"
        let rawAnthropic = try await Harnesses.select(configuration: configuration, directory: directory)
        let anthropic = try XCTUnwrap(rawAnthropic as? AnthropicAdapter)
        XCTAssertEqual(anthropic.configuration.providers.anthropic.model, "claude-test")
        await assertThrowsAsync { try await Harnesses.select(configuration: configuration, directory: directory, yolo: true) }
        XCTAssertTrue(Harnesses.inspectable(configuration: configuration).map(\.name).contains("anthropic"))
        do {
            try await AnthropicAdapter(configuration: Configuration()).detect(in: directory)
            XCTFail("Expected missing anthropic model error")
        } catch { XCTAssertTrue(String(describing: error).contains("providers.anthropic.model")) }

        configuration.executor = ["gemini"]
        configuration.providers.gemini.model = "gemini-test"
        configuration.providers.gemini.baseURL = "http://127.0.0.1:8080/v1beta"
        let rawGemini = try await Harnesses.select(configuration: configuration, directory: directory)
        let gemini = try XCTUnwrap(rawGemini as? GeminiAdapter)
        XCTAssertEqual(gemini.configuration.providers.gemini.model, "gemini-test")
        await assertThrowsAsync { try await Harnesses.select(configuration: configuration, directory: directory, yolo: true) }
        XCTAssertTrue(Harnesses.inspectable(configuration: configuration).map(\.name).contains("gemini"))
        do {
            try await GeminiAdapter(configuration: Configuration()).detect(in: directory)
            XCTFail("Expected missing gemini model error")
        } catch { XCTAssertTrue(String(describing: error).contains("providers.gemini.model")) }

        for provider in ["Ollama", "OpenAI", "Anthropic", "Gemini"] {
            XCTAssertTrue(
                Harnesses.unavailableHarnessMessage.contains(provider), "Unavailable harness message should mention \(provider)"
            )
        }
    }

    func testParallelAutoDetectionPreservesPriorityOrderAndRunsConcurrently() async throws {
        struct DelayedAdapter: HarnessAdapter {
            let name: String
            let delayNs: UInt64
            let available: Bool
            func detect(in directory: URL) async throws {
                try await Task.sleep(nanoseconds: delayNs)
                if !available { throw AgentError.message("unavailable") }
            }
            func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult {
                CommandResult(status: 0, output: "", timedOut: false)
            }
        }
        let adapters: [any HarnessAdapter] = [
            DelayedAdapter(name: "first-unavailable", delayNs: 80_000_000, available: false),
            DelayedAdapter(name: "second-winner", delayNs: 120_000_000, available: true),
            DelayedAdapter(name: "third-faster", delayNs: 10_000_000, available: true),
            DelayedAdapter(name: "fourth-slow", delayNs: 2_000_000_000, available: true),
        ]
        let start = ProcessInfo.processInfo.systemUptime
        let selected = await Harnesses.selectFirstAvailable(from: adapters, directory: FileManager.default.temporaryDirectory)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertEqual(selected?.name, "second-winner")
        XCTAssertLessThan(elapsed, 1.0, "Parallel probing should cancel slow lower-priority probes early")

        // Default auto-detect rotates all available preferred harnesses (codex, claude, agy) in order.
        let allPreferred: [any HarnessAdapter] = [
            DelayedAdapter(name: "codex", delayNs: 40_000_000, available: true),
            DelayedAdapter(name: "claude", delayNs: 20_000_000, available: true),
            DelayedAdapter(name: "pi", delayNs: 5_000_000, available: true),
            DelayedAdapter(name: "opencode", delayNs: 5_000_000, available: true),
            DelayedAdapter(name: "agy", delayNs: 10_000_000, available: true),
            DelayedAdapter(name: "copilot", delayNs: 5_000_000, available: true),
        ]
        let detectedAll = await Harnesses.selectDefaultAvailable(
            from: allPreferred, directory: FileManager.default.temporaryDirectory)
        XCTAssertEqual(detectedAll.map(\.name), ["codex", "claude", "agy"])

        // Subset of preferred harnesses returns only the installed ones in preferred order.
        let partialPreferred: [any HarnessAdapter] = [
            DelayedAdapter(name: "codex", delayNs: 10_000_000, available: false),
            DelayedAdapter(name: "claude", delayNs: 30_000_000, available: true),
            DelayedAdapter(name: "pi", delayNs: 5_000_000, available: true),
            DelayedAdapter(name: "agy", delayNs: 10_000_000, available: true),
        ]
        let detectedPartial = await Harnesses.selectDefaultAvailable(
            from: partialPreferred, directory: FileManager.default.temporaryDirectory)
        XCTAssertEqual(detectedPartial.map(\.name), ["claude", "agy"])

        // When none of codex/claude/agy is available, falls back to the first available remaining built-in.
        let fallbackOnly: [any HarnessAdapter] = [
            DelayedAdapter(name: "codex", delayNs: 10_000_000, available: false),
            DelayedAdapter(name: "claude", delayNs: 10_000_000, available: false),
            DelayedAdapter(name: "pi", delayNs: 10_000_000, available: false),
            DelayedAdapter(name: "opencode", delayNs: 20_000_000, available: true),
            DelayedAdapter(name: "agy", delayNs: 10_000_000, available: false),
            DelayedAdapter(name: "copilot", delayNs: 5_000_000, available: true),
        ]
        let detectedFallback = await Harnesses.selectDefaultAvailable(
            from: fallbackOnly, directory: FileManager.default.temporaryDirectory)
        XCTAssertEqual(detectedFallback.map(\.name), ["opencode"])
    }

    func testHarnessArgsAndIndependentReviewerModelSelection() async throws {
        var config = Configuration(agent: .testAgent)
        config.executor = ["claude"]
        config.harnessArgs = ["claude": ["--model", "claude-sonnet-4-5"], "reviewer": ["--model", "claude-opus-4-6"]]
        let directory = FileManager.default.temporaryDirectory
        let rawExecutor = try await Harnesses.select(configuration: config, directory: directory)
        let executor = try XCTUnwrap(rawExecutor as? CommandAdapter)
        XCTAssertEqual(
            executor.arguments,
            ["claude", "--print", "--permission-mode", "acceptEdits", "--model", "claude-sonnet-4-5", "{prompt}"])
        XCTAssertEqual(executor.requiredFlags, ["--print", "--permission-mode"])

        // When reviewer uses the same CLI harness, harnessArgs["reviewer"] overrides its --model flag cleanly.
        config.reviewer = "claude"
        let rawCLIRev = try await Harnesses.selectReviewer(configuration: config, directory: directory)
        let cliRev = try XCTUnwrap(rawCLIRev as? CommandAdapter)
        XCTAssertEqual(
            cliRev.arguments,
            ["claude", "--print", "--permission-mode", "acceptEdits", "--model", "claude-opus-4-6", "{prompt}"])

        // Native provider reviewer parses --model from harnessArgs["reviewer"] without mutating the executor.
        config.executor = ["anthropic"]
        config.providers.anthropic.model = "claude-sonnet-4-5"
        config.reviewer = "anthropic"
        let rawNativeExec = try await Harnesses.select(configuration: config, directory: directory)
        let nativeExec = try XCTUnwrap(rawNativeExec as? AnthropicAdapter)
        XCTAssertEqual(nativeExec.configuration.providers.anthropic.model, "claude-sonnet-4-5")
        let rawNativeRev = try await Harnesses.selectReviewer(configuration: config, directory: directory)
        let nativeRev = try XCTUnwrap(rawNativeRev as? AnthropicAdapter)
        XCTAssertEqual(nativeRev.configuration.providers.anthropic.model, "claude-opus-4-6")

        // Unsupported flags in harnessArgs["reviewer"] are rejected for native HTTP providers.
        var badNativeRev = config
        badNativeRev.harnessArgs["reviewer"] = ["--unknown-flag"]
        XCTAssertThrowsError(try badNativeRev.validate())

        // Native providers cannot be placed directly in harnessArgs.
        var invalid = Configuration(agent: .testAgent)
        invalid.harnessArgs = ["anthropic": ["--model", "x"]]
        XCTAssertThrowsError(try invalid.validate())
    }
}
