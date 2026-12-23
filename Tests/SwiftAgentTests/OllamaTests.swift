import Synchronization
import XCTest
@testable import SwiftAgentKit
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

final class OllamaTests: RepositoryTestCase {
    private final class TurnCounter: Sendable {
        private let count = Mutex(0)
        func next() -> Int {
            count.withLock {
                $0 += 1
                return $0
            }
        }
    }

    func testAgentEditsThroughToolsAndRunnerVerifiesCommit() async throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.providers.ollama.model = "fixture"
        configuration.providers.ollama.host = "http://192.168.1.50:11434"
        configuration.verification = ["test \"$(cat value.txt)\" = after"]
        var adapter = OllamaAdapter(configuration: configuration)
        let turn = TurnCounter()
        adapter.request = { endpoint, body, _ in
            XCTAssertEqual(body["model"]?.stringValue, "fixture")
            if endpoint == "api/show" { return ["capabilities": ["completion", "tools"]] }
            XCTAssertEqual(endpoint, "api/chat")
            XCTAssertEqual(body["stream"]?.boolValue, true)
            let messages = try XCTUnwrap(body["messages"]?.arrayValue)
            let tools = try XCTUnwrap(body["tools"]?.arrayValue)
            XCTAssertTrue(tools.contains { $0["function"]?["name"]?.stringValue == "run_command" })
            switch turn.next() {
            case 1:
                return Self.reply(calls: [
                    Self.call("list_files", [:]), Self.call("read_file", ["path": "value.txt"]),
                    Self.call("run_command", ["command": "git diff --stat"]),
                ])
            case 2:
                XCTAssertTrue(messages.contains { $0["content"]?.stringValue?.contains("1: before") == true })
                return Self.reply(calls: [
                    Self.call("replace_text", ["path": "value.txt", "old_text": "before", "new_text": "after"])
                ])
            default:
                XCTAssertEqual(messages.last?["tool_name"]?.stringValue, "replace_text")
                XCTAssertTrue(messages.contains { $0["thinking"]?.stringValue == "Inspect the fixture" })
                return Self.reply(content: "Correct fixture value\nVerified via SwiftAgent.")
            }
        }
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: configuration, harness: adapter, dataDirectory: data)
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertEqual(record.checks.first?.status, 0)
        XCTAssertEqual(try git(["show", record.branch + ":value.txt"]), "after")
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "before\n")
    }

    func testToolsRejectTraversalSymlinksAndProtectedWrites() async throws {
        let tools = WorkspaceTools(
            root: checkout, protectedPaths: ["value.txt", "swag.json"], deadline: ProcessInfo.processInfo.systemUptime + 10)
        let outside = temporary.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: checkout.appendingPathComponent("link"), withDestinationURL: temporary)
        for path in ["../outside.txt", outside.path, "link/outside.txt", ".git/config"] {
            await assertThrowsAsync({ try await tools.execute("read_file", arguments: ["path": .string(path)]) }, path)
            await assertThrowsAsync(
                { try await tools.execute("write_file", arguments: ["path": .string(path), "content": "bad"]) }, path)
        }
        for path in ["value.txt", "swag.json"] {
            await assertThrowsAsync(
                { try await tools.execute("write_file", arguments: ["path": .string(path), "content": "bad"]) }, path)
        }
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "outside")
    }

    func testGitProtectionIsScopedToWorkspaceRoot() async throws {
        let tools = WorkspaceTools(root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10)
        let nested = "fixtures/.git/config"
        XCTAssertNoThrow(try WorkspaceFiles.validateChange(path: nested, protectedPaths: []))
        _ = try await tools.execute("write_file", arguments: ["path": .string(nested), "content": "fixture metadata"])
        let readResult = try await tools.execute("read_file", arguments: ["path": .string(nested)])
        XCTAssertEqual(readResult, "1: fixture metadata")
        for path in [".git", ".git/config", "./.git/config"] {
            await assertThrowsAsync({ try await tools.execute("read_file", arguments: ["path": .string(path)]) }, path)
            await assertThrowsAsync(
                { try await tools.execute("write_file", arguments: ["path": .string(path), "content": "bad"]) }, path)
        }
        XCTAssertThrowsError(try WorkspaceFiles.validateChange(path: nested, protectedPaths: ["fixtures/*"]))
    }

    func testCIWorkflowsAreEditableUnlessExplicitlyProtected() async throws {
        let path = ".github/workflows/ci.yml"
        let tools = WorkspaceTools(root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10)
        for editable in ["Package.swift", ".env.example"] {
            _ = try await tools.execute("write_file", arguments: ["path": .string(editable), "content": "fixture"])
        }
        _ = try await tools.execute("write_file", arguments: ["path": .string(path), "content": "name: CI\n"])
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent(path), encoding: .utf8), "name: CI\n")
        XCTAssertNoThrow(try WorkspaceFiles.validateChange(path: path, protectedPaths: []))
        XCTAssertThrowsError(try WorkspaceFiles.validateChange(path: path, protectedPaths: [".github/*"]))
        let protected = WorkspaceTools(
            root: checkout, protectedPaths: [".github/*"], deadline: ProcessInfo.processInfo.systemUptime + 10)
        await assertThrowsAsync {
            try await protected.execute("write_file", arguments: ["path": .string(path), "content": "changed"])
        }
    }

    func testToolsSearchCreateReplaceAndPreserveExecutablePermissions() async throws {
        let tools = WorkspaceTools(root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10)
        _ = try await tools.execute("write_file", arguments: ["path": "src/value.sh", "content": "echo before\n"])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: checkout.appendingPathComponent("src/value.sh").path)
        let searchOutput = try await tools.execute("search", arguments: ["query": "echo before", "path": "src"])
        XCTAssertTrue(searchOutput.contains("src/value.sh:1:"))
        _ = try await tools.execute(
            "replace_text", arguments: ["path": "src/value.sh", "old_text": "before", "new_text": "after"])
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: checkout.appendingPathComponent("src/value.sh").path))
        await assertThrowsAsync {
            try await tools.execute(
                "replace_text", arguments: ["path": "src/value.sh", "old_text": "before", "new_text": "after"])
        }
        let listing = try await tools.execute("list_files", arguments: ["path": "src"])
        XCTAssertEqual(listing, "src/value.sh")
    }

    func testStandardAndTasksListingsSkipBuildArtifacts() async throws {
        for path in [".build", "node_modules/library", "tasks"] {
            try FileManager.default.createDirectory(
                at: checkout.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try write(".build/cache.txt", "cache")
        try write("node_modules/library/index.js", "dependency")
        try write("tasks/assignment.md", "Assignment")
        for mode in [ExecutionMode.standard] {
            let tools = WorkspaceTools(
                root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10, mode: mode)
            let listing = try await tools.execute("list_files", arguments: [:])
            XCTAssertTrue(listing.contains("tasks/assignment.md"))
            XCTAssertFalse(listing.contains("cache.txt"))
            XCTAssertFalse(listing.contains("index.js"))
        }
    }

    func testShellAndGitAreAvailableWithoutYoloInWorktree() async throws {
        let tools = WorkspaceTools(root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10)
        XCTAssertTrue(tools.schemas.contains { $0.name == "run_command" })
        let git = try await tools.execute("run_command", arguments: ["command": "git status --short"])
        XCTAssertTrue(git.contains("Exit status: 0"))
        let output = try await tools.execute("run_command", arguments: ["command": "printf shell > shell.txt"])
        XCTAssertTrue(output.contains("Exit status: 0"))
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("shell.txt"), encoding: .utf8), "shell")
    }

    func testModelErrorsTurnLimitAndMalformedMessagesCannotProduceCommit() async throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.providers.ollama.model = "fixture"
        configuration.providers.ollama.maxTurns = 1
        var adapter = OllamaAdapter(configuration: configuration)
        adapter.request = { _, _, _ in ["capabilities": ["completion"]] }
        let detectAdapter = adapter
        await assertThrowsAsync { try await detectAdapter.detect(in: self.checkout) }
        adapter.request = { _, _, _ in Self.reply(calls: [Self.call("read_file", ["path": "value.txt"])]) }
        let exhausted = try await adapter.run(prompt: "test", cwd: checkout, timeout: 10)
        XCTAssertEqual(exhausted.status, 1)
        adapter.request = { _, _, _ in ["message": ["role": "assistant", "content": "incomplete"]] }
        let incompleteAdapter = adapter
        await assertThrowsAsync { try await incompleteAdapter.run(prompt: "test", cwd: self.checkout, timeout: 10) }
        adapter.request = { _, _, _ in Self.reply(content: "") }
        let emptyAdapter = adapter
        await assertThrowsAsync { try await emptyAdapter.run(prompt: "test", cwd: self.checkout, timeout: 10) }
    }

    func testUnfinishedAgentCannotPublishPartialEdits() async throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.providers.ollama.model = "fixture"
        configuration.providers.ollama.maxTurns = 1
        configuration.verification = []
        var adapter = OllamaAdapter(configuration: configuration)
        adapter.request = { endpoint, _, _ in
            if endpoint == "api/show" { return ["capabilities": ["tools"]] }
            return Self.reply(calls: [Self.call("write_file", ["path": "value.txt", "content": "partial edit"])])
        }
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: configuration, harness: adapter, dataDirectory: data)
        XCTAssertEqual(record.outcome, .harnessFailed)
        try assertNoCommit()
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "before\n")
    }

    func testToolErrorsAreReturnedToModelAndCanBeCorrected() async throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.providers.ollama.model = "fixture"
        var adapter = OllamaAdapter(configuration: configuration)
        let turn = TurnCounter()
        adapter.request = { _, body, _ in
            if turn.next() == 1 { return Self.reply(calls: [Self.call("unknown_tool", [:])]) }
            let messages = try XCTUnwrap(body["messages"]?.arrayValue)
            XCTAssertTrue(messages.last?["content"]?.stringValue?.contains("Unknown tool: unknown_tool") == true)
            return Self.reply(content: "No candidate")
        }
        let result = try await adapter.run(prompt: "test", cwd: checkout, timeout: 10)
        XCTAssertEqual(result.status, 0)
    }

    func testTimeoutAndCancellationStopAgentTools() async throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.providers.ollama.model = "fixture"
        var adapter = OllamaAdapter(configuration: configuration)
        adapter.request = { _, _, _ in
            XCTFail("Should stop before HTTP request")
            return [:]
        }
        let timedOut = try await adapter.run(prompt: "test", cwd: checkout, timeout: -1).timedOut
        XCTAssertTrue(timedOut)
        CLISignals.requested = 1
        let cancelledAdapter = adapter
        await assertThrowsAsync {
            try await self.withCLISignals { try await cancelledAdapter.run(prompt: "test", cwd: self.checkout, timeout: 10) }
        }
    }

    func testSearchSupportsRegexCaseInsensitivityAndFilePattern() async throws {
        let tools = WorkspaceTools(root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10)
        _ = try await tools.execute(
            "write_file", arguments: ["path": "Sources/App.swift", "content": "let Greeting = \"Hello\"\n"])
        _ = try await tools.execute("write_file", arguments: ["path": "README.md", "content": "greeting = hello\n"])
        let insensitive = try await tools.execute(
            "search", arguments: ["query": "greeting", "case_insensitive": true, "file_pattern": "*.swift"])
        XCTAssertTrue(insensitive.contains("Sources/App.swift:1:"))
        XCTAssertFalse(insensitive.contains("README.md"))

        let regex = try await tools.execute("search", arguments: ["query": "Greeting\\s*=\\s*\"Hello\"", "regex": true])
        XCTAssertTrue(regex.contains("Sources/App.swift:1:"))
        XCTAssertFalse(regex.contains("README.md"))

        await assertThrowsAsync { try await tools.execute("search", arguments: ["query": "[", "regex": true]) }
        await assertThrowsAsync { try await tools.execute("search", arguments: ["query": "x", "regex": "yes"]) }
    }

    func testCompactMessagesPreservesSystemUserAndRecentTurns() {
        var messages: [[String: JSONValue]] = [
            ["role": "system", "content": "system prompt"], ["role": "user", "content": "mission prompt"],
        ]
        for turn in 0..<8 {
            messages.append(["role": "assistant", "content": .string("step \(turn)")])
            messages.append(["role": "tool", "tool_name": "read_file", "content": .string(String(repeating: "x", count: 2000))])
        }
        let compacted = NativeToolLoop.compactMessages(messages, contextLength: 4096)
        XCTAssertEqual(compacted[0]["content"]?.stringValue, "system prompt")
        XCTAssertEqual(compacted[1]["content"]?.stringValue, "mission prompt")
        XCTAssertTrue(compacted[3]["content"]?.stringValue?.contains("[earlier tool output compacted]") == true)
        XCTAssertEqual(compacted.last?["content"]?.stringValue?.count, 2000)

        // Also verify Anthropic tool_result blocks are compacted while keeping initial user prompt and tail intact.
        var anthropicMessages: [[String: JSONValue]] = [["role": "user", "content": "mission prompt"]]
        for turn in 0..<8 {
            anthropicMessages.append(["role": "assistant", "content": [["type": "text", "text": .string("step \(turn)")]]])
            anthropicMessages.append([
                "role": "user",
                "content": [
                    [
                        "type": "tool_result", "tool_use_id": .string("t\(turn)"),
                        "content": .string(String(repeating: "y", count: 2000)),
                    ]
                ],
            ])
        }
        let compactedAnthropic = NativeToolLoop.compactMessages(anthropicMessages, contextLength: 4096)
        XCTAssertEqual(compactedAnthropic[0]["content"]?.stringValue, "mission prompt")
        let earlierBlock = compactedAnthropic[2]["content"]?.arrayValue?.first
        XCTAssertTrue(earlierBlock?["content"]?.stringValue?.contains("[earlier tool output compacted]") == true)
        let recentBlock = compactedAnthropic.last?["content"]?.arrayValue?.first
        XCTAssertEqual(recentBlock?["content"]?.stringValue?.count, 2000)
    }

    func testEditLinesToolReplacesInclusiveRangeAndValidatesBounds() async throws {
        let tools = WorkspaceTools(root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10)
        _ = try await tools.execute("write_file", arguments: ["path": "lines.txt", "content": "one\ntwo\nthree\nfour\n"])
        let result = try await tools.execute(
            "edit_lines", arguments: ["path": "lines.txt", "start_line": 2, "end_line": 3, "new_text": "TWO\nTHREE"])
        XCTAssertEqual(result, "Lines 2-3 updated")
        XCTAssertEqual(
            try String(contentsOf: checkout.appendingPathComponent("lines.txt"), encoding: .utf8), "one\nTWO\nTHREE\nfour\n")
        await assertThrowsAsync {
            try await tools.execute(
                "edit_lines", arguments: ["path": "lines.txt", "start_line": 0, "end_line": 1, "new_text": "x"])
        }
        await assertThrowsAsync {
            try await tools.execute(
                "edit_lines", arguments: ["path": "lines.txt", "start_line": 2, "end_line": 20, "new_text": "x"])
        }
    }

    func testOpenAIAdapterExecutesToolLoopAndValidatesEndpointSettings() async throws {
        var config = Configuration(agent: .testAgent)
        config.executor = ["openai"]
        config.providers.openai.baseURL = "http://127.0.0.1:8080/v1"
        config.providers.openai.model = "local-coder"
        config.verification = ["test \"$(cat value.txt)\" = after"]

        var adapter = OpenAIAdapter(configuration: config)
        let detectAdapter = adapter
        await assertNoThrowAsync { try await detectAdapter.detect(in: self.checkout) }

        let turn = TurnCounter()
        adapter.request = { endpoint, body, _ in
            XCTAssertEqual(endpoint, "chat/completions")
            XCTAssertEqual(body["model"]?.stringValue, "local-coder")
            if turn.next() == 1 {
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
            let messages = try XCTUnwrap(body["messages"]?.arrayValue)
            XCTAssertEqual(messages.last?["tool_call_id"]?.stringValue, "call_1")
            return [
                "choices": [["message": ["role": "assistant", "content": "Updated value via OpenAI tool loop"]]],
                "usage": ["prompt_tokens": 150, "completion_tokens": 25],
            ]
        }

        var harnessUsage: TokenUsage?
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config, harness: adapter, dataDirectory: data,
            onEvent: { event in if event.type == .harnessFinished { harnessUsage = event.usage } })
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertEqual(record.usage, TokenUsage(inputTokens: 150, outputTokens: 25, turns: 2))
        XCTAssertEqual(harnessUsage, record.usage)
        XCTAssertEqual(try git(["show", record.branch + ":value.txt"]), "after")
    }

    func testAnthropicAdapterExecutesToolLoopAndTracksUsage() async throws {
        var config = Configuration(agent: .testAgent)
        config.executor = ["anthropic"]
        config.providers.anthropic.baseURL = "http://127.0.0.1:8080/v1"
        config.providers.anthropic.model = "claude-fixture"
        config.verification = ["test \"$(cat value.txt)\" = after"]

        var adapter = AnthropicAdapter(configuration: config)
        let detectAdapter = adapter
        await assertNoThrowAsync { try await detectAdapter.detect(in: self.checkout) }

        let turn = TurnCounter()
        adapter.request = { endpoint, body, _ in
            XCTAssertEqual(endpoint, "messages")
            XCTAssertEqual(body["model"]?.stringValue, "claude-fixture")
            let systemBlocks = try XCTUnwrap(body["system"]?.arrayValue)
            XCTAssertEqual(systemBlocks.first?["type"]?.stringValue, "text")
            XCTAssertEqual(systemBlocks.first?["cache_control"]?["type"]?.stringValue, "ephemeral")
            let tools = try XCTUnwrap(body["tools"]?.arrayValue)
            XCTAssertTrue(tools.contains { $0["name"]?.stringValue == "replace_text" && $0["input_schema"] != nil })
            XCTAssertEqual(tools.last?["cache_control"]?["type"]?.stringValue, "ephemeral")
            if turn.next() == 1 {
                return [
                    "role": "assistant",
                    "content": [
                        ["type": "text", "text": "Updating value.txt"],
                        [
                            "type": "tool_use", "id": "toolu_99", "name": "replace_text",
                            "input": ["path": "value.txt", "old_text": "before", "new_text": "after"],
                        ],
                    ], "usage": ["input_tokens": 100, "output_tokens": 30],
                ]
            }
            let messages = try XCTUnwrap(body["messages"]?.arrayValue)
            let lastContent = try XCTUnwrap(messages.last?["content"]?.arrayValue)
            XCTAssertEqual(lastContent.first?["type"]?.stringValue, "tool_result")
            XCTAssertEqual(lastContent.first?["tool_use_id"]?.stringValue, "toolu_99")
            return [
                "role": "assistant", "content": [["type": "text", "text": "Update value via Anthropic tool loop"]],
                "usage": ["input_tokens": 140, "output_tokens": 20],
            ]
        }

        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config, harness: adapter, dataDirectory: data)
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertEqual(record.usage, TokenUsage(inputTokens: 240, outputTokens: 50, turns: 2))
        XCTAssertEqual(try git(["show", record.branch + ":value.txt"]), "after")
        let logPath = try XCTUnwrap(record.logPath)
        let logText = try String(contentsOfFile: logPath, encoding: .utf8)
        XCTAssertTrue(logText.contains("=== Turn 1"))
        XCTAssertTrue(logText.contains("Tool replace_text("))
        XCTAssertTrue(logText.contains("=== Turn 2"))
    }

    func testWorkspaceToolsDeleteMoveAndGitignoreFiltering() async throws {
        try write(".gitignore", "ignored-dir/\n*.tmp\n")
        try FileManager.default.createDirectory(
            at: checkout.appendingPathComponent("ignored-dir"), withIntermediateDirectories: true)
        try write("ignored-dir/secret.txt", "ignored-hit\n")
        try write("scratch.tmp", "ignored-hit\n")
        try write("visible.txt", "visible-hit\n")

        let tools = WorkspaceTools(
            root: checkout, protectedPaths: ["value.txt"], deadline: ProcessInfo.processInfo.systemUptime + 10)
        let listed = try await tools.execute("list_files", arguments: [:])
        XCTAssertTrue(listed.contains("visible.txt"))
        XCTAssertFalse(listed.contains("ignored-dir/secret.txt"))
        XCTAssertFalse(listed.contains("scratch.tmp"))

        let search = try await tools.execute("search", arguments: ["query": "hit"])
        XCTAssertTrue(search.contains("visible.txt:1:"))
        XCTAssertFalse(search.contains("ignored-dir/secret.txt"))

        let moved = try await tools.execute("move_file", arguments: ["from": "visible.txt", "to": "moved/visible.txt"])
        XCTAssertEqual(moved, "File moved")
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("visible.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("moved/visible.txt").path))

        let deleted = try await tools.execute("delete_file", arguments: ["path": "moved/visible.txt"])
        XCTAssertEqual(deleted, "File deleted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("moved/visible.txt").path))

        // Protected paths cannot be deleted or moved.
        await assertThrowsAsync { try await tools.execute("delete_file", arguments: ["path": "value.txt"]) }
        await assertThrowsAsync { try await tools.execute("move_file", arguments: ["from": "value.txt", "to": "other.txt"]) }
    }

    func testFallbackFileListingSupportsSingleFileSkipsBuildDirsAndIgnoresSymlinks() async throws {
        let fm = FileManager.default
        let plain = temporary.appendingPathComponent("plain-workspace")
        let outside = temporary.appendingPathComponent("external-material")
        try fm.createDirectory(at: plain.appendingPathComponent("notes"), withIntermediateDirectories: true)
        try fm.createDirectory(at: plain.appendingPathComponent(".build"), withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)

        try write("notes/guide.txt", "needle in guide\n", at: plain)
        try write("notes/z-after.txt", "after sibling\n", at: plain)
        try write("build", "regular file named build\n", at: plain)
        try write(".build/cache.txt", "needle in cache\n", at: plain)
        try write("secret.txt", "needle outside\n", at: outside)

        try fm.createSymbolicLink(at: plain.appendingPathComponent("ext-dir"), withDestinationURL: outside)
        try fm.createSymbolicLink(
            at: plain.appendingPathComponent("ext-file.txt"), withDestinationURL: outside.appendingPathComponent("secret.txt"))
        try fm.createSymbolicLink(
            at: plain.appendingPathComponent("internal-file.txt"),
            withDestinationURL: plain.appendingPathComponent("notes/guide.txt"))
        try fm.createSymbolicLink(
            at: plain.appendingPathComponent("internal-dir"), withDestinationURL: plain.appendingPathComponent("notes"))
        try fm.createSymbolicLink(
            at: plain.appendingPathComponent("broken-link"),
            withDestinationURL: temporary.appendingPathComponent("missing/very/long/nonexistent/target"))
        try fm.createSymbolicLink(
            at: plain.appendingPathComponent("notes/a-link"), withDestinationURL: outside.appendingPathComponent("secret.txt"))

        let plainTools = WorkspaceTools(root: plain, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10)
        let plainAll = try await plainTools.execute("list_files", arguments: [:])
        XCTAssertEqual(plainAll, "notes/guide.txt\nnotes/z-after.txt")
        let plainSingle = try await plainTools.execute("list_files", arguments: ["path": "notes/guide.txt"])
        XCTAssertEqual(plainSingle, "notes/guide.txt")
        let plainSingleSearch = try await plainTools.execute(
            "search", arguments: ["query": "needle", "path": "notes/guide.txt"])
        XCTAssertEqual(plainSingleSearch, "notes/guide.txt:1: needle in guide")
        let buildDirList = try await plainTools.execute("list_files", arguments: ["path": ".build"])
        XCTAssertEqual(buildDirList, "")
        let buildFileList = try await plainTools.execute("list_files", arguments: ["path": ".build/cache.txt"])
        XCTAssertEqual(buildFileList, "")
        let plainSearch = try await plainTools.execute("search", arguments: ["query": "needle"])
        XCTAssertEqual(plainSearch, "notes/guide.txt:1: needle in guide")

        // IO mode also uses the filesystem enumerator even inside a Git repository.
        try fm.createDirectory(at: checkout.appendingPathComponent("output"), withIntermediateDirectories: true)
        try write("output/report.txt", "summary needle\n")
        let ioTools = WorkspaceTools(
            root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10, mode: .io)
        let ioSingle = try await ioTools.execute("list_files", arguments: ["path": "output/report.txt"])
        XCTAssertEqual(ioSingle, "output/report.txt")
        let ioSearch = try await ioTools.execute("search", arguments: ["query": "needle", "path": "output/report.txt"])
        XCTAssertEqual(ioSearch, "output/report.txt:1: summary needle")
    }

    func testNativeAdaptersAcceptNullToolCallsAndRejectMalformedToolCalls() async throws {
        var openAIConfig = Configuration(agent: .testAgent)
        openAIConfig.providers.openai.model = "local-coder"
        var openAI = OpenAIAdapter(configuration: openAIConfig)
        openAI.request = { _, _, _ in ["choices": [["message": ["role": "assistant", "content": "Done", "tool_calls": nil]]]] }
        let openAIResult = try await openAI.run(prompt: "test", cwd: checkout, timeout: 10)
        XCTAssertEqual(openAIResult.status, 0)
        XCTAssertEqual(openAIResult.output, "Done")

        openAI.request = { _, _, _ in
            ["choices": [["message": ["role": "assistant", "content": "Done", "tool_calls": "invalid"]]]]
        }
        let malformedOpenAI = openAI
        await assertThrowsAsync { try await malformedOpenAI.run(prompt: "test", cwd: self.checkout, timeout: 10) }

        var ollamaConfig = Configuration(agent: .testAgent)
        ollamaConfig.providers.ollama.model = "fixture"
        var ollama = OllamaAdapter(configuration: ollamaConfig)
        ollama.request = { _, _, _ in ["done": true, "message": ["role": "assistant", "content": "Done", "tool_calls": nil]] }
        let ollamaResult = try await ollama.run(prompt: "test", cwd: checkout, timeout: 10)
        XCTAssertEqual(ollamaResult.status, 0)
        XCTAssertEqual(ollamaResult.output, "Done")

        ollama.request = { _, _, _ in
            ["done": true, "message": ["role": "assistant", "content": "Done", "tool_calls": "invalid"]]
        }
        let malformedOllama = ollama
        await assertThrowsAsync { try await malformedOllama.run(prompt: "test", cwd: self.checkout, timeout: 10) }
    }

    func testCompactMessagesCountsToolCallPayloadsAndDropsOldestTurnGroups() {
        let largeArg = String(repeating: "x", count: 8_000)
        var messages: [[String: JSONValue]] = [["role": "system", "content": "sys"], ["role": "user", "content": "mission"]]
        for idx in 0..<6 {
            messages.append([
                "role": "assistant", "content": "",
                "tool_calls": .array([
                    .object([
                        "id": .string("call_\(idx)"), "type": "function",
                        "function": .object(["name": "write_file", "arguments": .string(largeArg)]),
                    ])
                ]),
            ])
            messages.append(["role": "tool", "tool_call_id": .string("call_\(idx)"), "content": "File written"])
        }
        let compacted = NativeToolLoop.compactMessages(messages, contextLength: 4096)
        XCTAssertLessThan(compacted.count, messages.count)
        XCTAssertEqual(compacted.first?["role"]?.stringValue, "system")
        XCTAssertTrue(
            compacted.contains {
                $0["role"]?.stringValue == "system" && ($0["content"]?.stringValue?.contains("omitted") == true)
            })
    }

    func testConcurrentReadOnlyToolBatchPreservesDeterministicOrder() async throws {
        try write("alpha.txt", "alpha-content\n")
        try write("beta.txt", "beta-content\n")
        var config = Configuration(agent: .testAgent)
        config.providers.openai.model = "fixture"
        var adapter = OpenAIAdapter(configuration: config)
        let turn = TurnCounter()
        adapter.request = { _, body, _ in
            if turn.next() == 1 {
                return [
                    "choices": [
                        [
                            "message": [
                                "role": "assistant",
                                "tool_calls": [
                                    [
                                        "id": "c1", "type": "function",
                                        "function": ["name": "read_file", "arguments": #"{"path":"alpha.txt"}"#],
                                    ],
                                    [
                                        "id": "c2", "type": "function",
                                        "function": ["name": "read_file", "arguments": #"{"path":"beta.txt"}"#],
                                    ],
                                    [
                                        "id": "c3", "type": "function",
                                        "function": ["name": "search", "arguments": #"{"query":"beta-content"}"#],
                                    ],
                                ],
                            ]
                        ]
                    ]
                ]
            }
            let messages = try XCTUnwrap(body["messages"]?.arrayValue)
            let toolMessages = messages.filter { $0["role"]?.stringValue == "tool" }
            XCTAssertEqual(toolMessages.map { $0["tool_call_id"]?.stringValue }, ["c1", "c2", "c3"])
            XCTAssertTrue(toolMessages[0]["content"]?.stringValue?.contains("alpha-content") == true)
            XCTAssertTrue(toolMessages[1]["content"]?.stringValue?.contains("beta-content") == true)
            XCTAssertTrue(toolMessages[2]["content"]?.stringValue?.contains("beta.txt:1:") == true)
            return ["choices": [["message": ["role": "assistant", "content": "Inspected all"]]]]
        }
        let result = try await adapter.run(prompt: "inspect", cwd: checkout, timeout: 10)
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output, "Inspected all")
        XCTAssertTrue(result.transcript?.contains("Tool read_file(") == true)
    }

    func testGeminiAdapterExecutesToolLoopTracksCachedUsageAndCompactsAnthropicWithTouchedFiles() async throws {
        var config = Configuration(agent: .testAgent)
        config.providers.gemini.model = "gemini-2.5-pro"
        config.providers.gemini.baseURL = "http://127.0.0.1:8080/v1beta"
        config.providers.gemini.temperature = 0.3
        try config.validate()

        var adapter = GeminiAdapter(configuration: config)
        try await adapter.detect(in: checkout)
        let turn = TurnCounter()
        adapter.request = { endpoint, body, _ in
            XCTAssertTrue(endpoint.hasPrefix("models/gemini-2.5-pro:streamGenerateContent?alt=sse"))
            XCTAssertEqual(body["generationConfig"]?["temperature"], .double(0.3))
            // Gemini schema must strip additionalProperties from tool declarations.
            let decls = try XCTUnwrap(body["tools"]?.arrayValue?.first?["functionDeclarations"]?.arrayValue)
            XCTAssertFalse(decls.isEmpty)
            for decl in decls { XCTAssertNil(decl["parameters"]?["additionalProperties"]) }
            if turn.next() == 1 {
                return [
                    "candidates": [
                        [
                            "content": [
                                "role": "model",
                                "parts": [
                                    [
                                        "functionCall": [
                                            "id": "call-1", "name": "replace_text",
                                            "args": ["path": "value.txt", "old_text": "before", "new_text": "after"],
                                        ]
                                    ]
                                ],
                            ]
                        ]
                    ], "usageMetadata": ["promptTokenCount": 400, "candidatesTokenCount": 20, "cachedContentTokenCount": 250],
                ]
            }
            let contents = try XCTUnwrap(body["contents"]?.arrayValue)
            let lastParts = try XCTUnwrap(contents.last?["parts"]?.arrayValue)
            XCTAssertEqual(lastParts.first?["functionResponse"]?["name"]?.stringValue, "replace_text")
            return [
                "candidates": [["content": ["role": "model", "parts": [["text": "Updated value via Gemini"]]]]],
                "usageMetadata": ["promptTokenCount": 450, "candidatesTokenCount": 15, "cachedContentTokenCount": 300],
            ]
        }
        let result = try await adapter.run(prompt: "update value", cwd: checkout, timeout: 10)
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output, "Updated value via Gemini")
        XCTAssertEqual(result.usage?.inputTokens, 850)
        XCTAssertEqual(result.usage?.outputTokens, 35)
        XCTAssertEqual(result.usage?.cachedInputTokens, 550)
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "after\n")

        // Anthropic compaction annotates head user message with touched files instead of dropping silently.
        var anthropicMessages: [[String: JSONValue]] = [["role": "user", "content": "Mission prompt"]]
        let bigBody = String(repeating: "a", count: 4000)
        for idx in 0..<8 {
            anthropicMessages.append([
                "role": "assistant",
                "content": .array([
                    .object([
                        "type": "tool_use", "id": .string("tu_\(idx)"), "name": "write_file",
                        "input": .object(["path": .string("Sources/File\(idx).swift"), "content": .string(bigBody)]),
                    ])
                ]),
            ])
            anthropicMessages.append([
                "role": "user",
                "content": .array([
                    .object([
                        "type": "tool_result", "tool_use_id": .string("tu_\(idx)"),
                        "content": idx == 0 ? "Tool error: path invalid" : "File written",
                    ])
                ]),
            ])
        }
        let compacted = NativeToolLoop.compactMessages(anthropicMessages, contextLength: 4096)
        let headContent = try XCTUnwrap(compacted.first?["content"]?.stringValue)
        XCTAssertTrue(headContent.contains("omitted to stay within context budget"))
        XCTAssertTrue(headContent.contains("Sources/File0.swift"))
        XCTAssertTrue(headContent.contains("tool errors encountered: 1"))

        // Custom headers validation on native cloud providers.
        config.providers.openai.headers = ["X-Title": "SwiftAgent"]
        XCTAssertNoThrow(try config.validate())
        config.providers.openai.headers = ["Bad Header": "value"]
        XCTAssertThrowsError(try config.validate())
    }

    func testGeminiAdapterExcludesThoughtPartsFromOutputTaskAndCommitSummary() async throws {
        var config = Configuration(agent: .testAgent)
        config.providers.gemini.model = "gemini-2.5-pro"
        // Loopback endpoint: detect() must not depend on a host GEMINI_API_KEY (requests are stubbed below).
        config.providers.gemini.baseURL = "http://127.0.0.1:8080/v1beta"
        config.verification = ["test \"$(cat value.txt)\" = after"]
        var adapter = GeminiAdapter(configuration: config)
        let turn = TurnCounter()
        adapter.request = { _, body, _ in
            if turn.next() == 1 {
                return [
                    "candidates": [
                        [
                            "content": [
                                "role": "model",
                                "parts": [
                                    [
                                        "text": "Plan: inspect and edit value.txt", "thought": true,
                                        "thoughtSignature": "sig_plan",
                                    ], ["text": "Applying replace_text now.", "thought": true],
                                    [
                                        "functionCall": [
                                            "id": "call-1", "name": "replace_text",
                                            "args": ["path": "value.txt", "old_text": "before", "new_text": "after"],
                                        ]
                                    ],
                                ],
                            ]
                        ]
                    ], "usageMetadata": ["promptTokenCount": 300, "candidatesTokenCount": 25],
                ]
            }
            // Prior model turn must retain thought parts and thoughtSignature in multi-turn history.
            let contents = try XCTUnwrap(body["contents"]?.arrayValue)
            let modelTurn = try XCTUnwrap(contents.first { $0["role"]?.stringValue == "model" }?.objectValue)
            let modelParts = try XCTUnwrap(modelTurn["parts"]?.arrayValue)
            XCTAssertEqual(modelParts.count, 3)
            XCTAssertEqual(modelParts[0]["thought"]?.boolValue, true)
            XCTAssertEqual(modelParts[0]["thoughtSignature"]?.stringValue, "sig_plan")
            XCTAssertEqual(modelParts[1]["thought"]?.boolValue, true)
            XCTAssertEqual(modelParts[2]["functionCall"]?["name"]?.stringValue, "replace_text")
            return [
                "candidates": [
                    [
                        "content": [
                            "role": "model",
                            "parts": [
                                [
                                    "text": "Secret reasoning: do not leak into summary", "thought": true,
                                    "thoughtSignature": "sig_verify",
                                ], ["text": "Update fixture value", "thought": false],
                                ["text": "\n\n- Verified via Gemini", "thoughtSignature": "sig_done"],
                            ],
                        ]
                    ]
                ], "usageMetadata": ["promptTokenCount": 340, "candidatesTokenCount": 20],
            ]
        }
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config, harness: adapter, dataDirectory: data)
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertEqual(record.task, "Update fixture value\n\n- Verified via Gemini")
        let commitMessage = try git(["log", "-1", "--format=%B", record.branch])
        XCTAssertTrue(commitMessage.contains("Update fixture value"), commitMessage)
        XCTAssertFalse(commitMessage.contains("Secret reasoning"), commitMessage)
        XCTAssertFalse(commitMessage.contains("Plan: inspect"), commitMessage)
        if let logPath = record.logPath {
            let log = try String(contentsOfFile: logPath, encoding: .utf8)
            XCTAssertFalse(log.contains("Secret reasoning"), log)
            XCTAssertFalse(log.contains("Plan: inspect"), log)
        }
    }

    func testGeminiAdapterRejectsThoughtOnlyFinalResponse() async throws {
        var config = Configuration(agent: .testAgent)
        config.providers.gemini.model = "gemini-2.5-pro"
        var adapter = GeminiAdapter(configuration: config)
        adapter.request = { _, _, _ in
            ["candidates": [["content": ["role": "model", "parts": [["text": "Only internal thought", "thought": true]]]]]]
        }
        await assertThrowsAsync {
            try await adapter.run(prompt: "update value", cwd: checkout, timeout: 10)
        } verify: { error in
            XCTAssertTrue(String(describing: error).contains("neither tool calls nor a final response"), "\(error)")
        }
    }

    func testPlaintextHTTPRejectedForNonLoopbackAuthenticatedProviders() async throws {
        for loopback in ["127.0.0.1", "127.0.0.2", "localhost", "LOCALHOST.", "::1", "[::1]"] {
            XCTAssertTrue(HTTPTransport.isLoopbackHost(loopback), loopback)
        }
        for remote in ["192.168.1.50", "api.openai.com", "127.0.0.1.example.com", "localhost.example.com", ""] {
            XCTAssertFalse(HTTPTransport.isLoopbackHost(remote), remote)
        }

        // Plaintext HTTP without credentials (e.g., LAN Ollama) remains allowed.
        XCTAssertNoThrow(try HTTPTransport.validateBaseURL("http://192.168.1.50:11434", provider: "Ollama", headers: [:]))
        // Loopback HTTP and remote HTTPS remain allowed with API keys.
        for allowedURL in [
            "https://api.example.com/v1", "http://127.0.0.1:8080/v1", "http://localhost:8080/v1", "http://[::1]:8080/v1",
        ] {
            XCTAssertNoThrow(
                try HTTPTransport.validateBaseURL(
                    allowedURL, provider: "OpenAI", headers: ["Authorization": "Bearer test-token"]), allowedURL)
        }
        // Non-loopback plaintext HTTP with credential headers must fail before any transport request.
        for (provider, headers) in [
            ("OpenAI", ["Authorization": "Bearer test-token"]), ("Anthropic", ["x-api-key": "test-token"]),
            ("Gemini", ["x-goog-api-key": "test-token"]),
        ] {
            XCTAssertThrowsError(
                try HTTPTransport.validateBaseURL("http://192.0.2.10:8080/v1", provider: provider, headers: headers)
            ) { error in XCTAssertTrue(String(describing: error).contains("plaintext HTTP"), "\(error)") }
        }

        await assertThrowsAsync {
            try await HTTPTransport.postOpenAISSEStream(
                provider: "OpenAI", host: "http://192.0.2.10:8080/v1", endpoint: "chat/completions", body: [:], timeout: 2,
                headers: ["Authorization": "Bearer test-token"], maxRetries: 0)
        } verify: { error in
            XCTAssertTrue(String(describing: error).contains("plaintext HTTP"), "\(error)")
        }
        await assertThrowsAsync {
            try await HTTPTransport.postAnthropicSSEStream(
                provider: "Anthropic", host: "http://192.0.2.10:8080/v1", endpoint: "messages", body: [:], timeout: 2,
                headers: ["x-api-key": "test-token"], maxRetries: 0)
        } verify: { error in
            XCTAssertTrue(String(describing: error).contains("plaintext HTTP"), "\(error)")
        }
        await assertThrowsAsync {
            try await HTTPTransport.postGeminiSSEStream(
                provider: "Gemini", host: "http://192.0.2.10:8080/v1beta", endpoint: "models/m:streamGenerateContent?alt=sse",
                body: [:], timeout: 2, headers: ["x-goog-api-key": "test-token"], maxRetries: 0)
        } verify: { error in
            XCTAssertTrue(String(describing: error).contains("plaintext HTTP"), "\(error)")
        }

        // Adapter detect() rejects non-loopback http:// when API key env var is present or auth header is configured.
        var openAIConfig = Configuration(agent: .testAgent)
        openAIConfig.providers.openai.model = "gpt-fixture"
        openAIConfig.providers.openai.baseURL = "http://api.example.com/v1"
        openAIConfig.providers.openai.apiKeyEnv = "PATH"
        await assertThrowsAsync {
            try await OpenAIAdapter(configuration: openAIConfig).detect(in: self.checkout)
        } verify: { error in
            XCTAssertTrue(String(describing: error).contains("plaintext HTTP"), "\(error)")
        }

        var anthropicConfig = Configuration(agent: .testAgent)
        anthropicConfig.providers.anthropic.model = "claude-fixture"
        anthropicConfig.providers.anthropic.baseURL = "http://api.example.com/v1"
        anthropicConfig.providers.anthropic.apiKeyEnv = "PATH"
        await assertThrowsAsync {
            try await AnthropicAdapter(configuration: anthropicConfig).detect(in: self.checkout)
        } verify: { error in
            XCTAssertTrue(String(describing: error).contains("plaintext HTTP"), "\(error)")
        }

        var geminiConfig = Configuration(agent: .testAgent)
        geminiConfig.providers.gemini.model = "gemini-fixture"
        geminiConfig.providers.gemini.baseURL = "http://api.example.com/v1beta"
        geminiConfig.providers.gemini.apiKeyEnv = "PATH"
        await assertThrowsAsync {
            try await GeminiAdapter(configuration: geminiConfig).detect(in: self.checkout)
        } verify: { error in
            XCTAssertTrue(String(describing: error).contains("plaintext HTTP"), "\(error)")
        }

        // Loopback IPv6 and HTTPS endpoints pass detect().
        openAIConfig.providers.openai.baseURL = "http://[::1]:8080/v1"
        try await OpenAIAdapter(configuration: openAIConfig).detect(in: checkout)
        geminiConfig.providers.gemini.baseURL = "https://api.example.com/v1beta"
        try await GeminiAdapter(configuration: geminiConfig).detect(in: checkout)
    }

    func testSearchRegexGuardsAgainstCatastrophicBacktrackingAndOversizedPatterns() async throws {
        let tools = WorkspaceTools(root: checkout, protectedPaths: [], deadline: ProcessInfo.processInfo.systemUptime + 10)
        let evilLine = String(repeating: "a", count: 40) + "!\n"
        let longLine = String(repeating: "let x = 1; ", count: 1000) + "targetMarker\n"
        _ = try await tools.execute(
            "write_file", arguments: ["path": "src/sample.txt", "content": .string(evilLine + longLine)])

        // Legitimate regex still matches on long lines.
        let found = try await tools.execute("search", arguments: ["query": "target\\w+", "path": "src", "regex": true])
        XCTAssertTrue(found.contains("src/sample.txt:2:"), found)

        // Catastrophic backtracking regex must abort quickly instead of hanging.
        let start = ProcessInfo.processInfo.systemUptime
        await assertThrowsAsync {
            try await tools.execute("search", arguments: ["query": "(a+)+$", "path": "src", "regex": true])
        } verify: { error in
            XCTAssertTrue(String(describing: error).contains("backtracking limit"), "\(error)")
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 3.0)

        // Overlong regex pattern is rejected upfront.
        let hugePattern = String(repeating: "a", count: WorkspaceTools.maxRegexPatternBytes + 1)
        await assertThrowsAsync {
            try await tools.execute("search", arguments: ["query": .string(hugePattern), "path": "src", "regex": true])
        } verify: { error in
            XCTAssertTrue(String(describing: error).contains("maximum length"), "\(error)")
        }
    }

    private static func call(_ name: String, _ arguments: [String: JSONValue]) -> JSONValue {
        .object(["function": .object(["name": .string(name), "arguments": .object(arguments)])])
    }
    private static func reply(content: String = "", calls: [JSONValue] = []) -> [String: JSONValue] {
        [
            "done": true,
            "message": [
                "role": "assistant", "content": .string(content), "thinking": "Inspect the fixture",
                "tool_calls": .array(calls),
            ],
        ]
    }
}
