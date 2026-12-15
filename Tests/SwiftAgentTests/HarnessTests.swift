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
}
