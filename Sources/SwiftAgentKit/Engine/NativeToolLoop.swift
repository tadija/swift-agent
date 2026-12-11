import Foundation

/// Shared tool-calling execution loop for native HTTP model harnesses (Ollama and OpenAI-compatible).
enum NativeToolLoop {
    static let systemPrompt =
        "You are a workspace agent in a tool-calling loop. Follow the supplied execution contract and mission. Use the supplied tools to inspect and edit the workspace. Tool errors are recoverable: correct the arguments and retry. Finish with a concise explanation after completing your work. Use run_command for Git inspection, builds, and tests. The orchestrator also runs baseline and final verification independently."

    struct ToolCall {
        enum Arguments {
            case valid([String: Any])
            case invalid(String)
        }
        let id: String?
        let name: String
        let arguments: Arguments
    }

    struct TurnResponse {
        let assistantMessage: [String: Any]
        let content: String?
        let toolCalls: [ToolCall]
        let inputTokens: Int?
        let outputTokens: Int?

        init(
            assistantMessage: [String: Any], content: String?, toolCalls: [ToolCall], inputTokens: Int? = nil,
            outputTokens: Int? = nil
        ) {
            self.assistantMessage = assistantMessage
            self.content = content
            self.toolCalls = toolCalls
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
        }
    }

    static func compactMessages(_ messages: [[String: Any]], contextLength: Int) -> [[String: Any]] {
        let characterBudget = max(4096, contextLength * 3)
        func messageLength(_ message: [String: Any]) -> Int { (message["content"] as? String)?.count ?? 0 }
        var total = messages.reduce(0) { $0 + messageLength($1) }
        guard total > characterBudget, messages.count > 8 else { return messages }
        var result = messages
        let protectedTailStart = result.count - 6
        for index in 2..<protectedTailStart where total > characterBudget {
            guard result[index]["role"] as? String == "tool", let content = result[index]["content"] as? String,
                content.count > 256
            else { continue }
            let compacted = String(content.prefix(200)) + "\n[earlier tool output compacted]"
            total -= content.count - compacted.count
            result[index]["content"] = compacted
        }
        return result
    }

    static func run(
        provider: String, prompt: String, cwd: URL, timeout: TimeInterval, maxTurns: Int, contextLength: Int,
        configuration: Configuration,
        sendTurn: (_ messages: [[String: Any]], _ tools: [[String: Any]], _ remaining: TimeInterval) async throws ->
            TurnResponse, formatToolMessage: (_ call: ToolCall, _ output: String) -> [String: Any]
    ) async throws -> CommandResult {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let tools = WorkspaceTools(
            root: cwd, protectedPaths: configuration.workspace.protectedPaths, deadline: deadline,
            mode: configuration.workspace.mode)
        var messages: [[String: Any]] = [["role": "system", "content": systemPrompt], ["role": "user", "content": prompt]]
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
                    messages.append(formatToolMessage(call, WorkspaceTools.bounded(output)))
                }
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
