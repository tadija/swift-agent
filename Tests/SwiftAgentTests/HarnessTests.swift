import XCTest
@testable import SwiftAgentKit

final class HarnessTests: XCTestCase {
    func testFinalMessageCapturePreservesPromptAndCleansTemporaryFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let adapter = CommandAdapter(
            name: "fixture",
            arguments: [
                "/bin/sh", "-c", "printf '%s' \"$1\" > \"$2\"; printf '%s' \"$2\" > output-path; printf 'noise'; exit 7",
                "fixture", "{prompt}", "{output}",
            ], capturesFinalMessage: true)
        let prompt = "Keep {cwd}, {output}, {prompt}, '$HOME' and `literal` unchanged."
        let result = try await adapter.run(prompt: prompt, cwd: directory, timeout: 5)
        XCTAssertEqual(result.output, prompt)
        XCTAssertEqual(result.status, 7)
        XCTAssertFalse(result.timedOut)
        let path = try String(contentsOf: directory.appendingPathComponent("output-path"), encoding: .utf8)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testYoloDetectionRejectsUnsupportedFlag() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Use a harmless help probe representing an older CLI that lacks the bypass flag.
        let adapter = CommandAdapter(
            name: "fixture", arguments: ["fixture", "--print", "--auto", "{prompt}"], helpArguments: ["/bin/echo", "--print"])
        await assertThrowsAsync { try await adapter.detect(in: directory) }
    }

    func testMissingFinalMessageFallsBackToCommandOutput() async throws {
        let adapter = CommandAdapter(
            name: "fixture", arguments: ["/bin/sh", "-c", "printf 'fallback'; exit 3", "fixture", "{output}", "{prompt}"],
            capturesFinalMessage: true)
        let result = try await adapter.run(prompt: "test", cwd: FileManager.default.temporaryDirectory, timeout: 5)
        XCTAssertEqual(result.output, "fallback")
        XCTAssertEqual(result.status, 3)
    }

    func testCommandAdapterParsesStructuredAndSummaryTokenUsage() async throws {
        let jsonUsage = CommandAdapter.parseUsage(
            from: #"{"type":"result","result":"ok","num_turns":3,"usage":{"input_tokens":1200,"output_tokens":340}}"#)
        XCTAssertEqual(jsonUsage, TokenUsage(inputTokens: 1200, outputTokens: 340, turns: 3))

        let ndjsonStderr = CommandAdapter.parseUsage(
            from: "Update docs", stderr: "info\n{\"usage\":{\"prompt_tokens\":500,\"completion_tokens\":80}}\n")
        XCTAssertEqual(ndjsonStderr, TokenUsage(inputTokens: 500, outputTokens: 80, turns: 1))

        let textUsage = CommandAdapter.parseUsage(from: "Done", stderr: "Summary: input tokens: 1,500 output tokens: 250\n")
        XCTAssertEqual(textUsage, TokenUsage(inputTokens: 1500, outputTokens: 250, turns: 1))

        let adapter = CommandAdapter(
            name: "fixture",
            arguments: [
                "/bin/sh", "-c",
                "printf 'Update value\\n'; printf '{\"usage\":{\"input_tokens\":400,\"output_tokens\":60}}\\n' >&2", "fixture",
                "{prompt}",
            ])
        let result = try await adapter.run(prompt: "test", cwd: FileManager.default.temporaryDirectory, timeout: 5)
        XCTAssertEqual(result.usage, TokenUsage(inputTokens: 400, outputTokens: 60, turns: 1))
    }

    func testPromptFileDeliveryWritesAndCleansTemporaryPromptFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let adapter = CommandAdapter(
            name: "file-tool",
            arguments: ["/bin/sh", "-c", "printf '%s' \"$1\" > prompt-path; cat \"$1\"", "file-tool", "{prompt_file}"],
            isCustom: true)
        let prompt = "Large prompt with {prompt} and {prompt_file} literals."
        let result = try await adapter.run(prompt: prompt, cwd: directory, timeout: 5)
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout, prompt)
        let path = try String(contentsOf: directory.appendingPathComponent("prompt-path"), encoding: .utf8)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testStdinSentinelAndLargePromptFallbackAvoidArgvLimits() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let stdinAdapter = CommandAdapter(name: "stdin-tool", arguments: ["/bin/sh", "-c", "cat", "{stdin}"], isCustom: true)
        let stdinResult = try await stdinAdapter.run(prompt: "via stdin sentinel", cwd: directory, timeout: 5)
        XCTAssertEqual(stdinResult.status, 0)
        XCTAssertEqual(stdinResult.stdout, "via stdin sentinel")

        let fallbackAdapter = CommandAdapter(
            name: "fallback-tool", arguments: ["/bin/sh", "-c", "printf 'argv:%s' \"$1\"", "fallback-tool", "{prompt}"],
            largePromptFallback: .stdin(["/bin/sh", "-c", "printf 'stdin:'; cat"]), argvPromptByteLimit: 16)
        let small = try await fallbackAdapter.run(prompt: "short", cwd: directory, timeout: 5)
        XCTAssertEqual(small.stdout, "argv:short")
        let large = try await fallbackAdapter.run(prompt: String(repeating: "x", count: 32), cwd: directory, timeout: 5)
        XCTAssertEqual(large.stdout, "stdin:" + String(repeating: "x", count: 32))

        let fileFallbackAdapter = CommandAdapter(
            name: "file-fallback", arguments: ["/bin/sh", "-c", "printf 'argv:%s' \"$1\"", "file-fallback", "{prompt}"],
            largePromptFallback: .promptFile(["/bin/sh", "-c", "printf 'file:'; cat \"$1\"", "file-fallback", "{prompt_file}"]),
            argvPromptByteLimit: 16)
        let fileLarge = try await fileFallbackAdapter.run(prompt: String(repeating: "y", count: 24), cwd: directory, timeout: 5)
        XCTAssertEqual(fileLarge.stdout, "file:" + String(repeating: "y", count: 24))

        let streamJSONAdapter = CommandAdapter(
            name: "agy-fallback", arguments: ["/bin/sh", "-c", "printf 'argv:%s' \"$1\"", "agy-fallback", "{prompt}"],
            largePromptFallback: .streamJSON([
                "/bin/sh", "-c",
                """
                cat > "$1"
                printf '%s\n' '{"event":"init","conversation_id":"c1"}'
                printf '%s\n' '{"event":"result","result":{"status":"SUCCESS","response":"decoded-ok","num_turns":2,"usage":{"input_tokens":120,"output_tokens":34}}}'
                """, "agy-fallback", directory.appendingPathComponent("stream-in.jsonl").path,
            ]), argvPromptByteLimit: 16)
        let streamPayload = String(repeating: "z", count: 24)
        let streamResult = try await streamJSONAdapter.run(prompt: streamPayload, cwd: directory, timeout: 5)
        XCTAssertEqual(streamResult.status, 0)
        XCTAssertEqual(streamResult.stdout, "decoded-ok")
        XCTAssertEqual(streamResult.usage, TokenUsage(inputTokens: 120, outputTokens: 34, turns: 2))
        let sentLine = try String(contentsOf: directory.appendingPathComponent("stream-in.jsonl"), encoding: .utf8)
        let sentObj = try JSONValue.decodeObject(from: Data(sentLine.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        XCTAssertEqual(sentObj["event"]?.stringValue, "user")
        XCTAssertEqual(sentObj["message"]?.objectValue?["content"]?.stringValue, streamPayload)
    }

    func testAllBuiltInCLIHarnessesConfigureLargePromptFallbacksWithExtraArgs() {
        var config = Configuration()
        for name in ["codex", "claude", "pi", "opencode", "agy", "copilot"] {
            config.harnessArgs[name] = ["--model", "test-\(name)"]
        }
        let builtins = Harnesses.builtins(yolo: false, configuration: config).compactMap { $0 as? CommandAdapter }
        XCTAssertEqual(Set(builtins.map(\.name)), ["codex", "claude", "pi", "opencode", "agy", "copilot"])
        for adapter in builtins {
            guard let fallback = adapter.largePromptFallback else {
                XCTFail("Expected largePromptFallback for \(adapter.name)")
                continue
            }
            XCTAssertTrue(
                fallback.arguments.contains("test-\(adapter.name)"), "Missing harnessArgs in fallback for \(adapter.name)")
        }
    }
}
