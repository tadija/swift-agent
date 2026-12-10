import XCTest
@testable import SwiftAgentKit
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

final class OllamaTests: RepositoryTestCase {
    func testAgentEditsThroughToolsAndRunnerVerifiesCommit() throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.harness.ollama.model = "fixture"
        configuration.harness.ollama.host = "http://192.168.1.50:11434"
        configuration.verification = ["test \"$(cat value.txt)\" = after"]
        var adapter = OllamaAdapter(configuration: configuration)
        var turn = 0
        adapter.request = { endpoint, body, _ in
            XCTAssertEqual(body["model"] as? String, "fixture")
            if endpoint == "api/show" { return ["capabilities": ["completion", "tools"]] }
            XCTAssertEqual(endpoint, "api/chat")
            XCTAssertEqual(body["stream"] as? Bool, false)
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
            XCTAssertTrue(tools.contains { ($0["function"] as? [String: Any])?["name"] as? String == "run_command" })
            turn += 1
            switch turn {
            case 1:
                return self.reply(calls: [
                    self.call("list_files", [:]), self.call("read_file", ["path": "value.txt"]),
                    self.call("run_command", ["command": "git diff --stat"]),
                ])
            case 2:
                XCTAssertTrue(messages.contains { ($0["content"] as? String)?.contains("1: before") == true })
                return self.reply(calls: [
                    self.call("replace_text", ["path": "value.txt", "old_text": "before", "new_text": "after"])
                ])
            default:
                XCTAssertEqual(messages.last?["tool_name"] as? String, "replace_text")
                XCTAssertTrue(messages.contains { $0["thinking"] as? String == "Inspect the fixture" })
                return self.reply(content: "Correct fixture value\nVerified via SwiftAgent.")
            }
        }
        let record = try Runner(agent: .testAgent).run(
            at: checkout, configuration: configuration, harness: adapter, dataDirectory: data)
        XCTAssertEqual(record.outcome, "committed", record.detail ?? "")
        XCTAssertEqual(record.checks.first?.status, 0)
        XCTAssertEqual(try git(["show", record.branch + ":value.txt"]), "after")
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "before\n")
    }

    func testToolsRejectTraversalSymlinksAndProtectedWrites() throws {
        let tools = OllamaTools(
            root: checkout, protectedPaths: ["value.txt", "swag.json"], deadline: ProcessInfo.processInfo.systemUptime + 10)
        let outside = temporary.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: checkout.appendingPathComponent("link"), withDestinationURL: temporary)
        for path in ["../outside.txt", outside.path, "link/outside.txt", ".git/config"] {
            XCTAssertThrowsError(try tools.execute("read_file", arguments: ["path": path]), path)
            XCTAssertThrowsError(try tools.execute("write_file", arguments: ["path": path, "content": "bad"]), path)
        }
        for path in ["value.txt", "swag.json"] {
            XCTAssertThrowsError(try tools.execute("write_file", arguments: ["path": path, "content": "bad"]), path)
        }
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "outside")
    }

    func testGitProtectionIsScopedToWorkspaceRoot() throws {
        let tools = OllamaTools(root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10)
        let nested = "fixtures/.git/config"
        XCTAssertNoThrow(try WorkspaceFiles.validateChange(path: nested, protectedPaths: []))
        _ = try tools.execute("write_file", arguments: ["path": nested, "content": "fixture metadata"])
        XCTAssertEqual(try tools.execute("read_file", arguments: ["path": nested]), "1: fixture metadata")
        for path in [".git", ".git/config", "./.git/config"] {
            XCTAssertThrowsError(try tools.execute("read_file", arguments: ["path": path]), path)
            XCTAssertThrowsError(try tools.execute("write_file", arguments: ["path": path, "content": "bad"]), path)
        }
        XCTAssertThrowsError(try WorkspaceFiles.validateChange(path: nested, protectedPaths: ["fixtures/*"]))
    }

    func testCIWorkflowsAreEditableUnlessExplicitlyProtected() throws {
        let path = ".github/workflows/ci.yml"
        let tools = OllamaTools(root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10)
        for editable in ["Package.swift", ".env.example"] {
            _ = try tools.execute("write_file", arguments: ["path": editable, "content": "fixture"])
        }
        _ = try tools.execute("write_file", arguments: ["path": path, "content": "name: CI\n"])
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent(path), encoding: .utf8), "name: CI\n")
        XCTAssertNoThrow(try WorkspaceFiles.validateChange(path: path, protectedPaths: []))
        XCTAssertThrowsError(try WorkspaceFiles.validateChange(path: path, protectedPaths: [".github/*"]))
        let protected = OllamaTools(
            root: checkout, protectedPaths: [".github/*"], deadline: ProcessInfo.processInfo.systemUptime + 10)
        XCTAssertThrowsError(try protected.execute("write_file", arguments: ["path": path, "content": "changed"]))
    }

    func testToolsSearchCreateReplaceAndPreserveExecutablePermissions() throws {
        let tools = OllamaTools(root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10)
        _ = try tools.execute("write_file", arguments: ["path": "src/value.sh", "content": "echo before\n"])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: checkout.appendingPathComponent("src/value.sh").path)
        XCTAssertTrue(
            try tools.execute("search", arguments: ["query": "echo before", "path": "src"]).contains("src/value.sh:1:"))
        _ = try tools.execute("replace_text", arguments: ["path": "src/value.sh", "old_text": "before", "new_text": "after"])
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: checkout.appendingPathComponent("src/value.sh").path))
        XCTAssertThrowsError(
            try tools.execute("replace_text", arguments: ["path": "src/value.sh", "old_text": "before", "new_text": "after"]))
        let listing = try tools.execute("list_files", arguments: ["path": "src"])
        XCTAssertEqual(listing, "src/value.sh")
    }

    func testStandardAndTasksListingsSkipBuildArtifacts() throws {
        for path in [".build", "node_modules/library", "tasks"] {
            try FileManager.default.createDirectory(
                at: checkout.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try write(".build/cache.txt", "cache")
        try write("node_modules/library/index.js", "dependency")
        try write("tasks/assignment.md", "Assignment")
        for mode in [ExecutionMode.standard, .tasks] {
            let tools = OllamaTools(
                root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10, mode: mode)
            let listing = try tools.execute("list_files", arguments: [:])
            XCTAssertTrue(listing.contains("tasks/assignment.md"))
            XCTAssertFalse(listing.contains("cache.txt"))
            XCTAssertFalse(listing.contains("index.js"))
        }
    }

    func testShellAndGitAreAvailableWithoutYoloInWorktree() throws {
        let tools = OllamaTools(root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10)
        XCTAssertTrue(tools.schemas.contains { ($0["function"] as? [String: Any])?["name"] as? String == "run_command" })
        let git = try tools.execute("run_command", arguments: ["command": "git status --short"])
        XCTAssertTrue(git.contains("Exit status: 0"))
        let output = try tools.execute("run_command", arguments: ["command": "printf shell > shell.txt"])
        XCTAssertTrue(output.contains("Exit status: 0"))
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("shell.txt"), encoding: .utf8), "shell")
    }

    func testModelErrorsTurnLimitAndMalformedMessagesCannotProduceCommit() throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.harness.ollama.model = "fixture"
        configuration.harness.ollama.maxTurns = 1
        var adapter = OllamaAdapter(configuration: configuration)
        adapter.request = { _, _, _ in ["capabilities": ["completion"]] }
        XCTAssertThrowsError(try adapter.detect(in: checkout))
        adapter.request = { _, _, _ in self.reply(calls: [self.call("read_file", ["path": "value.txt"])]) }
        let exhausted = try adapter.run(prompt: "test", cwd: checkout, timeout: 10)
        XCTAssertEqual(exhausted.status, 1)
        adapter.request = { _, _, _ in ["message": ["role": "assistant", "content": "incomplete"]] }
        XCTAssertThrowsError(try adapter.run(prompt: "test", cwd: checkout, timeout: 10))
        adapter.request = { _, _, _ in self.reply(content: "") }
        XCTAssertThrowsError(try adapter.run(prompt: "test", cwd: checkout, timeout: 10))
    }

    func testUnfinishedAgentCannotPublishPartialEdits() throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.harness.ollama.model = "fixture"
        configuration.harness.ollama.maxTurns = 1
        configuration.verification = []
        var adapter = OllamaAdapter(configuration: configuration)
        adapter.request = { endpoint, _, _ in
            if endpoint == "api/show" { return ["capabilities": ["tools"]] }
            return self.reply(calls: [self.call("write_file", ["path": "value.txt", "content": "partial edit"])])
        }
        let record = try Runner(agent: .testAgent).run(
            at: checkout, configuration: configuration, harness: adapter, dataDirectory: data)
        XCTAssertEqual(record.outcome, "harness_failed")
        try assertNoCommit()
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "before\n")
    }

    func testToolErrorsAreReturnedToModelAndCanBeCorrected() throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.harness.ollama.model = "fixture"
        var adapter = OllamaAdapter(configuration: configuration)
        var turn = 0
        adapter.request = { _, body, _ in
            turn += 1
            if turn == 1 { return self.reply(calls: [self.call("unknown_tool", [:])]) }
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            XCTAssertTrue((messages.last?["content"] as? String)?.contains("Unknown tool: unknown_tool") == true)
            return self.reply(content: "No candidate")
        }
        XCTAssertEqual(try adapter.run(prompt: "test", cwd: checkout, timeout: 10).status, 0)
    }

    func testTimeoutAndCancellationStopAgentTools() throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.harness.ollama.model = "fixture"
        var adapter = OllamaAdapter(configuration: configuration)
        adapter.request = { _, _, _ in
            XCTFail("Should stop before HTTP request");
            return [:]
        }
        XCTAssertTrue(try adapter.run(prompt: "test", cwd: checkout, timeout: -1).timedOut)
        CLISignals.requested = 1
        XCTAssertThrowsError(try adapter.run(prompt: "test", cwd: checkout, timeout: 10))
    }

    func testSearchSupportsRegexCaseInsensitivityAndFilePattern() throws {
        let tools = OllamaTools(root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10)
        _ = try tools.execute("write_file", arguments: ["path": "Sources/App.swift", "content": "let Greeting = \"Hello\"\n"])
        _ = try tools.execute("write_file", arguments: ["path": "README.md", "content": "greeting = hello\n"])
        let insensitive = try tools.execute(
            "search", arguments: ["query": "greeting", "case_insensitive": true, "file_pattern": "*.swift"])
        XCTAssertTrue(insensitive.contains("Sources/App.swift:1:"))
        XCTAssertFalse(insensitive.contains("README.md"))

        let regex = try tools.execute("search", arguments: ["query": "Greeting\\s*=\\s*\"Hello\"", "regex": true])
        XCTAssertTrue(regex.contains("Sources/App.swift:1:"))
        XCTAssertFalse(regex.contains("README.md"))

        XCTAssertThrowsError(try tools.execute("search", arguments: ["query": "[", "regex": true]))
        XCTAssertThrowsError(try tools.execute("search", arguments: ["query": "x", "regex": "yes"]))
    }

    func testCompactMessagesPreservesSystemUserAndRecentTurns() {
        var messages: [[String: Any]] = [
            ["role": "system", "content": "system prompt"], ["role": "user", "content": "mission prompt"],
        ]
        for turn in 0..<8 {
            messages.append(["role": "assistant", "content": "step \(turn)"])
            messages.append(["role": "tool", "tool_name": "read_file", "content": String(repeating: "x", count: 2000)])
        }
        let compacted = OllamaAdapter.compactMessages(messages, contextLength: 4096)
        XCTAssertEqual(compacted[0]["content"] as? String, "system prompt")
        XCTAssertEqual(compacted[1]["content"] as? String, "mission prompt")
        XCTAssertTrue((compacted[3]["content"] as? String)?.contains("[earlier tool output compacted]") == true)
        XCTAssertEqual((compacted.last?["content"] as? String)?.count, 2000)
    }

    func testEditLinesToolReplacesInclusiveRangeAndValidatesBounds() throws {
        let tools = OllamaTools(root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10)
        _ = try tools.execute("write_file", arguments: ["path": "lines.txt", "content": "one\ntwo\nthree\nfour\n"])
        let result = try tools.execute(
            "edit_lines", arguments: ["path": "lines.txt", "start_line": 2, "end_line": 3, "new_text": "TWO\nTHREE"])
        XCTAssertEqual(result, "Lines 2-3 updated")
        XCTAssertEqual(
            try String(contentsOf: checkout.appendingPathComponent("lines.txt"), encoding: .utf8), "one\nTWO\nTHREE\nfour\n")
        XCTAssertThrowsError(
            try tools.execute("edit_lines", arguments: ["path": "lines.txt", "start_line": 0, "end_line": 1, "new_text": "x"]))
        XCTAssertThrowsError(
            try tools.execute("edit_lines", arguments: ["path": "lines.txt", "start_line": 2, "end_line": 20, "new_text": "x"]))
    }

    func testOpenAIAdapterExecutesToolLoopAndValidatesEndpointSettings() throws {
        var config = Configuration(agent: .testAgent)
        config.harness.name = "openai"
        config.harness.openai.baseURL = "http://127.0.0.1:8080/v1"
        config.harness.openai.model = "local-coder"
        config.verification = ["test \"$(cat value.txt)\" = after"]

        var adapter = OpenAIAdapter(configuration: config)
        XCTAssertNoThrow(try adapter.detect(in: checkout))

        var turn = 0
        adapter.request = { endpoint, body, _ in
            XCTAssertEqual(endpoint, "chat/completions")
            XCTAssertEqual(body["model"] as? String, "local-coder")
            turn += 1
            if turn == 1 {
                return [
                    "choices": [
                        [
                            "message": [
                                "role": "assistant",
                                "tool_calls": [
                                    [
                                        "id": "call_1", "type": "function",
                                        "function": [
                                            "name": "replace_text",
                                            "arguments": #"{"path":"value.txt","old_text":"before","new_text":"after"}"#,
                                        ],
                                    ]
                                ],
                            ]
                        ]
                    ]
                ]
            }
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            XCTAssertEqual(messages.last?["tool_call_id"] as? String, "call_1")
            return ["choices": [["message": ["role": "assistant", "content": "Updated value via OpenAI tool loop"]]]]
        }

        let record = try Runner(agent: .testAgent).run(
            at: checkout, configuration: config, harness: adapter, dataDirectory: data)
        XCTAssertEqual(record.outcome, "committed", record.detail ?? "")
        XCTAssertEqual(try git(["show", record.branch + ":value.txt"]), "after")
    }

    private func call(_ name: String, _ arguments: [String: Any]) -> [String: Any] {
        ["function": ["name": name, "arguments": arguments]]
    }
    private func reply(content: String = "", calls: [[String: Any]] = []) -> [String: Any] {
        [
            "done": true,
            "message": ["role": "assistant", "content": content, "thinking": "Inspect the fixture", "tool_calls": calls],
        ]
    }
}
