import Foundation

/// Shared tool-calling execution loop for native HTTP model harnesses (Ollama, OpenAI, and Anthropic).
enum NativeToolLoop {
    static let systemPrompt =
        "You are a workspace agent in a tool-calling loop. Follow the supplied execution contract and mission. Use the supplied tools to inspect and edit the workspace. Tool errors are recoverable: correct the arguments and retry. Finish with a concise explanation after completing your work. Use run_command for Git inspection, builds, and tests. The orchestrator also runs baseline and final verification independently."

    static let toolFreeSystemPrompt =
        "Follow the supplied instructions directly and output only the requested response. Do not attempt to invoke tools or run commands."

    static func systemPrompt(allowTools: Bool) -> String { allowTools ? systemPrompt : toolFreeSystemPrompt }

    static let readOnlyTools: Set<String> = ["list_files", "read_file", "search"]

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
        let cachedInputTokens: Int?

        init(
            assistantMessage: [String: JSONValue], content: String?, toolCalls: [ToolCall], inputTokens: Int? = nil,
            outputTokens: Int? = nil, cachedInputTokens: Int? = nil
        ) {
            self.assistantMessage = assistantMessage
            self.content = content
            self.toolCalls = toolCalls
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
            self.cachedInputTokens = cachedInputTokens
        }
    }

    static func jsonCharacterCount(_ value: JSONValue) -> Int {
        switch value {
        case .null: return 4
        case .bool(let flag): return flag ? 4 : 5
        case .int(let number): return String(number).count
        case .double(let number): return String(number).count
        case .string(let text): return text.count
        case .array(let items): return items.reduce(2) { $0 + jsonCharacterCount($1) }
        case .object(let dict): return dict.reduce(2) { $0 + $1.key.count + jsonCharacterCount($1.value) }
        }
    }

    static func messageCharacterCount(_ message: [String: JSONValue]) -> Int {
        message.reduce(0) { sum, entry in sum + entry.key.count + jsonCharacterCount(entry.value) }
    }

    private static func isToolResultMessage(_ message: [String: JSONValue]) -> Bool {
        if message["role"]?.stringValue == "tool" { return true }
        if message["role"]?.stringValue == "user" {
            if let blocks = message["content"]?.arrayValue, blocks.contains(where: { $0["type"]?.stringValue == "tool_result" })
            {
                return true
            }
            if let parts = message["parts"]?.arrayValue, parts.contains(where: { $0["functionResponse"] != nil }) {
                return true
            }
        }
        return false
    }

    private static let mutatingTools: Set<String> = ["write_file", "replace_text", "edit_lines", "delete_file", "move_file"]

    private static func extractTouchedFiles(from messages: ArraySlice<[String: JSONValue]>) -> [String] {
        var paths: [String] = []
        var seen: Set<String> = []
        func record(_ path: String?) {
            guard let path, !path.isEmpty, seen.insert(path).inserted else { return }
            paths.append(path)
        }
        func inspectCall(name: String, arguments: [String: JSONValue]?) {
            guard mutatingTools.contains(name), let arguments else { return }
            record(arguments["path"]?.stringValue)
            record(arguments["from"]?.stringValue)
            record(arguments["to"]?.stringValue)
        }
        for message in messages {
            if let calls = message["tool_calls"]?.arrayValue {
                for call in calls {
                    guard let fn = call["function"]?.objectValue, let name = fn["name"]?.stringValue else { continue }
                    let args: [String: JSONValue]?
                    if let obj = fn["arguments"]?.objectValue {
                        args = obj
                    } else if let str = fn["arguments"]?.stringValue {
                        args = try? JSONValue.decodeObject(from: Data(str.utf8))
                    } else {
                        args = nil
                    }
                    inspectCall(name: name, arguments: args)
                }
            }
            if let blocks = message["content"]?.arrayValue {
                for block in blocks where block["type"]?.stringValue == "tool_use" {
                    if let name = block["name"]?.stringValue { inspectCall(name: name, arguments: block["input"]?.objectValue) }
                }
            }
            if let parts = message["parts"]?.arrayValue {
                for part in parts {
                    if let call = part["functionCall"]?.objectValue, let name = call["name"]?.stringValue {
                        inspectCall(name: name, arguments: call["args"]?.objectValue)
                    }
                }
            }
        }
        return paths
    }

    private static func extractToolErrorCount(from messages: ArraySlice<[String: JSONValue]>) -> Int {
        var count = 0
        for message in messages {
            if message["role"]?.stringValue == "tool", let content = message["content"]?.stringValue,
                content.hasPrefix("Tool error:")
            {
                count += 1
            } else if message["role"]?.stringValue == "user", let blocks = message["content"]?.arrayValue {
                for block in blocks where block["type"]?.stringValue == "tool_result" {
                    if block["content"]?.stringValue?.hasPrefix("Tool error:") == true { count += 1 }
                }
            } else if message["role"]?.stringValue == "user", let parts = message["parts"]?.arrayValue {
                for part in parts {
                    if part["functionResponse"]?["response"]?["result"]?.stringValue?.hasPrefix("Tool error:") == true {
                        count += 1
                    }
                }
            }
        }
        return count
    }

    static func compactMessages(_ messages: [[String: JSONValue]], contextLength: Int) -> [[String: JSONValue]] {
        let characterBudget = max(4096, contextLength * 3)
        var total = messages.reduce(0) { $0 + messageCharacterCount($1) }
        guard total > characterBudget, messages.count > 8 else { return messages }
        var result = messages
        let protectedHead = result.first?["role"]?.stringValue == "system" ? 2 : 1
        let protectedTailStart = result.count - 6
        guard protectedHead < protectedTailStart else { return result }

        // Pass 1: truncate verbose tool outputs in older middle turns while keeping turn structure intact.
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
            } else if result[index]["role"]?.stringValue == "user", var parts = result[index]["parts"]?.arrayValue {
                var changed = false
                for partIndex in parts.indices where total > characterBudget {
                    guard var obj = parts[partIndex].objectValue, var fnResp = obj["functionResponse"]?.objectValue,
                        var responseObj = fnResp["response"]?.objectValue, let content = responseObj["result"]?.stringValue,
                        content.count > 256
                    else { continue }
                    let compacted = String(content.prefix(200)) + "\n[earlier tool output compacted]"
                    total -= content.count - compacted.count
                    responseObj["result"] = .string(compacted)
                    fnResp["response"] = .object(responseObj)
                    obj["functionResponse"] = .object(fnResp)
                    parts[partIndex] = .object(obj)
                    changed = true
                }
                if changed { result[index]["parts"] = .array(parts) }
            }
        }

        // Pass 2: if still over budget (e.g. large write_file tool_calls payloads), drop oldest whole turn groups.
        guard total > characterBudget else { return result }
        let middleStart = protectedHead
        var middleEnd = result.count - 6
        // Avoid splitting an assistant+tool_result pair at the tail boundary.
        while middleEnd > middleStart && isToolResultMessage(result[middleEnd]) { middleEnd -= 1 }
        var droppedGroups = 0
        var droppedMessages: [[String: JSONValue]] = []
        while total > characterBudget && middleStart < middleEnd {
            var groupEnd = middleStart + 1
            while groupEnd < middleEnd && isToolResultMessage(result[groupEnd]) { groupEnd += 1 }
            let slice = result[middleStart..<groupEnd]
            let removedChars = slice.reduce(0) { $0 + messageCharacterCount($1) }
            droppedMessages.append(contentsOf: slice)
            result.removeSubrange(middleStart..<groupEnd)
            middleEnd -= (groupEnd - middleStart)
            total -= removedChars
            droppedGroups += 1
        }
        if droppedGroups > 0 {
            let touched = extractTouchedFiles(from: droppedMessages[...])
            let errorCount = extractToolErrorCount(from: droppedMessages[...])
            var details: [String] = []
            if !touched.isEmpty { details.append("files touched: \(touched.prefix(12).joined(separator: ", "))") }
            if errorCount > 0 { details.append("tool errors encountered: \(errorCount)") }
            let detailSuffix = details.isEmpty ? "" : "; " + details.joined(separator: "; ")
            let summaryNote = "[\(droppedGroups) earlier turn(s) omitted to stay within context budget\(detailSuffix)]"
            if result.first?["role"]?.stringValue == "system" {
                let marker: [String: JSONValue] = ["role": "system", "content": .string(summaryNote)]
                result.insert(marker, at: protectedHead)
            } else if var headUser = result.first, headUser["role"]?.stringValue == "user" {
                // Keep alternating user/assistant roles valid for Anthropic/Gemini by annotating the head user message.
                if let text = headUser["content"]?.stringValue {
                    headUser["content"] = .string(text + "\n\n" + summaryNote)
                    result[0] = headUser
                } else if var parts = headUser["parts"]?.arrayValue {
                    parts.append(.object(["text": .string("\n\n" + summaryNote)]))
                    headUser["parts"] = .array(parts)
                    result[0] = headUser
                }
            }
        }
        return result
    }

    private static func formatArgumentsSummary(_ arguments: ToolCall.Arguments) -> String {
        switch arguments {
        case .invalid(let message): return "<invalid: \(message)>"
        case .valid(let dict):
            guard let data = try? JSONValue.encodeObject(dict) else { return "{}" }
            let text = String(decoding: data, as: UTF8.self)
            return text.count <= 240 ? text : String(text.prefix(240)) + "…"
        }
    }

    private static func executeSingleCall(_ call: ToolCall, tools: WorkspaceTools) async throws -> String {
        try tools.checkBudget()
        switch call.arguments {
        case .invalid(let errorMessage): return "Tool error: \(errorMessage)"
        case .valid(let arguments):
            do { return try await tools.execute(call.name, arguments: arguments) } catch {
                try tools.checkBudget()
                return "Tool error: \(error)"
            }
        }
    }

    private static func executeCalls(
        _ calls: [ToolCall], tools: WorkspaceTools, provider: String, turn: Int
    ) async throws -> [(call: ToolCall, output: String)] {
        var results: [(call: ToolCall, output: String)] = []
        results.reserveCapacity(calls.count)
        var index = 0
        while index < calls.count {
            try tools.checkBudget()
            // Batch contiguous read-only tool calls concurrently while preserving deterministic result order.
            if readOnlyTools.contains(calls[index].name) {
                var batchEnd = index + 1
                while batchEnd < calls.count && readOnlyTools.contains(calls[batchEnd].name) { batchEnd += 1 }
                let batch = Array(calls[index..<batchEnd])
                for call in batch { ExecutionContext.onOutput?("[\(provider) turn \(turn)] tool: \(call.name)\n") }
                if batch.count == 1 {
                    let output = try await executeSingleCall(batch[0], tools: tools)
                    results.append((call: batch[0], output: WorkspaceTools.bounded(output)))
                } else {
                    let batchOutputs = try await withThrowingTaskGroup(of: (Int, String).self) { group in
                        for (offset, call) in batch.enumerated() {
                            group.addTask { (offset, try await executeSingleCall(call, tools: tools)) }
                        }
                        var ordered = [String](repeating: "", count: batch.count)
                        for try await (offset, output) in group { ordered[offset] = output }
                        return ordered
                    }
                    for (offset, call) in batch.enumerated() {
                        results.append((call: call, output: WorkspaceTools.bounded(batchOutputs[offset])))
                    }
                }
                index = batchEnd
            } else {
                let call = calls[index]
                ExecutionContext.onOutput?("[\(provider) turn \(turn)] tool: \(call.name)\n")
                let output = try await executeSingleCall(call, tools: tools)
                results.append((call: call, output: WorkspaceTools.bounded(output)))
                index += 1
            }
        }
        return results
    }

    static func run(
        provider: String, prompt: String, cwd: URL, timeout: TimeInterval, maxTurns: Int, contextLength: Int,
        configuration: Configuration, includeSystemMessageInHistory: Bool = true,
        initialUserMessage: [String: JSONValue]? = nil, allowTools: Bool = ExecutionContext.allowNativeTools,
        sendTurn: (_ messages: [[String: JSONValue]], _ tools: [WorkspaceToolSchema], _ remaining: TimeInterval) async throws ->
            TurnResponse, formatToolResults: (_ results: [(call: ToolCall, output: String)]) -> [[String: JSONValue]]
    ) async throws -> CommandResult {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let tools = WorkspaceTools(
            root: cwd, protectedPaths: configuration.workspace.protectedPaths, deadline: deadline,
            mode: configuration.workspace.mode)
        let activeTools = allowTools ? tools.schemas : []
        let activeMaxTurns = allowTools ? maxTurns : 1
        let activeSystemPrompt = systemPrompt(allowTools: allowTools)
        let firstUser = initialUserMessage ?? ["role": "user", "content": .string(prompt)]
        var messages: [[String: JSONValue]] =
            includeSystemMessageInHistory
            ? [["role": "system", "content": .string(activeSystemPrompt)], firstUser] : [firstUser]
        var totalInputTokens = 0
        var totalOutputTokens = 0
        var totalCachedInputTokens = 0
        var turns = 0
        var transcriptLines: [String] = ["Provider: \(provider)"]
        func currentUsage() -> TokenUsage {
            TokenUsage(
                inputTokens: totalInputTokens, outputTokens: totalOutputTokens, turns: turns,
                cachedInputTokens: totalCachedInputTokens > 0 ? totalCachedInputTokens : nil)
        }
        do {
            for _ in 0..<activeMaxTurns {
                try tools.checkBudget()
                let payloadMessages = compactMessages(messages, contextLength: contextLength)
                let turn = try await sendTurn(
                    payloadMessages, activeTools, max(0.001, deadline - ProcessInfo.processInfo.systemUptime))
                try tools.checkBudget()
                turns += 1
                totalInputTokens += turn.inputTokens ?? 0
                totalOutputTokens += turn.outputTokens ?? 0
                totalCachedInputTokens += turn.cachedInputTokens ?? 0
                messages.append(turn.assistantMessage)
                transcriptLines.append("=== Turn \(turns) (in: \(turn.inputTokens ?? 0), out: \(turn.outputTokens ?? 0)) ===")
                if let text = turn.content, !text.isEmpty {
                    transcriptLines.append("Assistant: \(text)")
                    if !text.hasSuffix("\n") { ExecutionContext.onOutput?("\n") }
                }
                if !allowTools && !turn.toolCalls.isEmpty {
                    throw AgentError.message("\(provider) attempted a tool call while tools are disabled")
                }
                if turn.toolCalls.isEmpty {
                    guard let content = turn.content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw AgentError.message("\(provider) returned neither tool calls nor a final response")
                    }
                    ExecutionContext.onOutput?("[\(provider) turn \(turns)] completed\n")
                    return CommandResult(
                        status: 0, output: content, timedOut: false, usage: currentUsage(),
                        transcript: transcriptLines.joined(separator: "\n"))
                }
                guard turn.toolCalls.count <= 16 else {
                    throw AgentError.message("\(provider) requested more than 16 tools in one turn")
                }
                let results = try await executeCalls(turn.toolCalls, tools: tools, provider: provider, turn: turns)
                for (call, output) in results {
                    let preview = output.count <= 300 ? output : String(output.prefix(300)) + "… (\(output.count) chars)"
                    transcriptLines.append("Tool \(call.name)(\(formatArgumentsSummary(call.arguments))) -> \(preview)")
                }
                messages.append(contentsOf: formatToolResults(results))
            }
            transcriptLines.append("Status: exceeded max turns (\(maxTurns))")
            return CommandResult(
                status: 1, output: "\(provider) exceeded max turns (\(maxTurns)) without finishing", timedOut: false,
                usage: currentUsage(), transcript: transcriptLines.joined(separator: "\n"))
        } catch {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                transcriptLines.append("Status: timed out")
                return CommandResult(
                    status: 1, output: "\(provider) iteration timed out", timedOut: true, usage: currentUsage(),
                    transcript: transcriptLines.joined(separator: "\n"))
            }
            throw error
        }
    }
}
