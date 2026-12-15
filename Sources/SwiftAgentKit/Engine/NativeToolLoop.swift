import Foundation

/// Shared tool-calling execution loop for native HTTP model harnesses (Ollama, OpenAI, and Anthropic).
enum NativeToolLoop {
    static let systemPrompt =
        "You are a workspace agent in a tool-calling loop. Follow the supplied execution contract and mission. Use the supplied tools to inspect and edit the workspace. Tool errors are recoverable: correct the arguments and retry. Finish with a concise explanation after completing your work. Use run_command for Git inspection, builds, and tests. The orchestrator also runs baseline and final verification independently."

    struct ToolCall: Sendable {
        enum Arguments: Sendable {
            case valid([String: JSONValue])
            case invalid(String)
        }
        let id: String?
        let name: String
        let arguments: Arguments
    }

    struct TurnResponse: Sendable {
        let assistantMessage: [String: JSONValue]
        let content: String?
        let toolCalls: [ToolCall]
        let inputTokens: Int?
        let outputTokens: Int?

        init(
            assistantMessage: [String: JSONValue], content: String?, toolCalls: [ToolCall], inputTokens: Int? = nil,
            outputTokens: Int? = nil
        ) {
            self.assistantMessage = assistantMessage
            self.content = content
            self.toolCalls = toolCalls
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
        }
    }

    static func compactMessages(_ messages: [[String: JSONValue]], contextLength: Int) -> [[String: JSONValue]] {
        let characterBudget = max(4096, contextLength * 3)
        func messageLength(_ message: [String: JSONValue]) -> Int {
            if let text = message["content"]?.stringValue { return text.count }
            if let blocks = message["content"]?.arrayValue {
                return blocks.reduce(0) { sum, block in
                    sum + (block["content"]?.stringValue?.count ?? block["text"]?.stringValue?.count ?? 0)
                }
            }
            return 0
        }
        var total = messages.reduce(0) { $0 + messageLength($1) }
        guard total > characterBudget, messages.count > 8 else { return messages }
        var result = messages
        let protectedHead = result.first?["role"]?.stringValue == "system" ? 2 : 1
        let protectedTailStart = result.count - 6
        guard protectedHead < protectedTailStart else { return result }
        for index in protectedHead..<protectedTailStart where total > characterBudget {
            if result[index]["role"]?.stringValue == "tool", let content = result[index]["content"]?.stringValue,
                content.count > 256
            {
                let compacted = String(content.prefix(200)) + "\n[earlier tool output compacted]"
                total -= content.count - compacted.count
                result[index]["content"] = .string(compacted)
            } else if result[index]["role"]?.stringValue == "user", var blocks = result[index]["content"]?.arrayValue {
                var changed = false
                for blockIndex in blocks.indices where total > characterBudget {
                    guard var obj = blocks[blockIndex].objectValue, obj["type"]?.stringValue == "tool_result",
                        let content = obj["content"]?.stringValue, content.count > 256
                    else { continue }
                    let compacted = String(content.prefix(200)) + "\n[earlier tool output compacted]"
                    total -= content.count - compacted.count
                    obj["content"] = .string(compacted)
                    blocks[blockIndex] = .object(obj)
                    changed = true
                }
                if changed { result[index]["content"] = .array(blocks) }
            }
        }
        return result
    }

    static func run(
        provider: String, prompt: String, cwd: URL, timeout: TimeInterval, maxTurns: Int, contextLength: Int,
        configuration: Configuration, includeSystemMessageInHistory: Bool = true,
        sendTurn: (_ messages: [[String: JSONValue]], _ tools: [WorkspaceToolSchema], _ remaining: TimeInterval) async throws ->
            TurnResponse, formatToolResults: (_ results: [(call: ToolCall, output: String)]) -> [[String: JSONValue]]
    ) async throws -> CommandResult {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let tools = WorkspaceTools(
            root: cwd, protectedPaths: configuration.workspace.protectedPaths, deadline: deadline,
            mode: configuration.workspace.mode)
        var messages: [[String: JSONValue]] =
            includeSystemMessageInHistory
            ? [["role": "system", "content": .string(systemPrompt)], ["role": "user", "content": .string(prompt)]]
            : [["role": "user", "content": .string(prompt)]]
        var totalInputTokens = 0
        var totalOutputTokens = 0
        var turns = 0
        do {
            for _ in 0..<maxTurns {
                try tools.checkBudget()
                let payloadMessages = compactMessages(messages, contextLength: contextLength)
                let turn = try await sendTurn(
                    payloadMessages, tools.schemas, max(0.001, deadline - ProcessInfo.processInfo.systemUptime))
                try tools.checkBudget()
                turns += 1
                totalInputTokens += turn.inputTokens ?? 0
                totalOutputTokens += turn.outputTokens ?? 0
                messages.append(turn.assistantMessage)
                if let text = turn.content, !text.isEmpty, !text.hasSuffix("\n") { ExecutionContext.onOutput?("\n") }
                if turn.toolCalls.isEmpty {
                    guard let content = turn.content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw AgentError.message("\(provider) returned neither tool calls nor a final response")
                    }
                    ExecutionContext.onOutput?("[\(provider) turn \(turns)] completed\n")
                    let usage = TokenUsage(inputTokens: totalInputTokens, outputTokens: totalOutputTokens, turns: turns)
                    return CommandResult(status: 0, output: content, timedOut: false, usage: usage)
                }
                guard turn.toolCalls.count <= 16 else {
                    throw AgentError.message("\(provider) requested more than 16 tools in one turn")
                }
                var results: [(call: ToolCall, output: String)] = []
                for call in turn.toolCalls {
                    try tools.checkBudget()
                    ExecutionContext.onOutput?("[\(provider) turn \(turns)] tool: \(call.name)\n")
                    let output: String
                    switch call.arguments {
                    case .invalid(let errorMessage): output = "Tool error: \(errorMessage)"
                    case .valid(let arguments):
                        do { output = try await tools.execute(call.name, arguments: arguments) } catch {
                            try tools.checkBudget()
                            output = "Tool error: \(error)"
                        }
                    }
                    results.append((call: call, output: WorkspaceTools.bounded(output)))
                }
                messages.append(contentsOf: formatToolResults(results))
            }
            let usage = TokenUsage(inputTokens: totalInputTokens, outputTokens: totalOutputTokens, turns: turns)
            return CommandResult(
                status: 1, output: "\(provider) exceeded max turns (\(maxTurns)) without finishing", timedOut: false,
                usage: usage)
        } catch {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                let usage = TokenUsage(inputTokens: totalInputTokens, outputTokens: totalOutputTokens, turns: turns)
                return CommandResult(status: 1, output: "\(provider) iteration timed out", timedOut: true, usage: usage)
            }
            throw error
        }
    }
}
