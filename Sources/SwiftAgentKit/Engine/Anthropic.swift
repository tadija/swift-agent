import Foundation

/// A native Anthropic Messages API agent reusing SwiftAgent's workspace tool loop.
struct AnthropicAdapter: HarnessAdapter {
    let name = "anthropic"
    let configuration: Configuration
    var request: @Sendable (String, [String: JSONValue], TimeInterval) async throws -> [String: JSONValue]

    init(configuration: Configuration) {
        self.configuration = configuration
        self.request = { endpoint, body, timeout in
            var headers = configuration.providers.anthropic.headers
            if headers["anthropic-version"] == nil { headers["anthropic-version"] = "2023-06-01" }
            if let key = ProcessInfo.processInfo.environment[configuration.providers.anthropic.apiKeyEnv],
                !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                headers["x-api-key"] = key
            }
            var streamingBody = body
            streamingBody["stream"] = .bool(true)
            return try await HTTPTransport.postAnthropicSSEStream(
                provider: "Anthropic", host: configuration.providers.anthropic.baseURL, endpoint: endpoint, body: streamingBody,
                timeout: timeout, headers: headers)
        }
    }

    func detect(in directory: URL) async throws {
        guard let model = configuration.providers.anthropic.model,
            !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw AgentError.message("Set providers.anthropic.model in configuration or pass --anthropic-model NAME") }
        let host = URLComponents(string: configuration.providers.anthropic.baseURL)?.host?.lowercased() ?? ""
        let isLoopback = ["127.0.0.1", "localhost", "::1"].contains(host)
        let key = ProcessInfo.processInfo.environment[configuration.providers.anthropic.apiKeyEnv]?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if !isLoopback && (key == nil || key!.isEmpty) {
            throw AgentError.message(
                "Set \(configuration.providers.anthropic.apiKeyEnv) in the environment for Anthropic harness")
        }
    }

    func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult {
        guard let model = configuration.providers.anthropic.model,
            !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw AgentError.message("Set providers.anthropic.model or --anthropic-model NAME") }
        return try await NativeToolLoop.run(
            provider: "Anthropic", prompt: prompt, cwd: cwd, timeout: timeout,
            maxTurns: configuration.providers.anthropic.maxTurns,
            contextLength: configuration.providers.anthropic.contextLength, configuration: configuration,
            includeSystemMessageInHistory: false,
            sendTurn: { payloadMessages, toolSchemas, remaining in
                let maxOutputTokens = min(16_384, max(4096, configuration.providers.anthropic.contextLength / 4))
                let cacheControl: JSONValue = .object(["type": "ephemeral"])
                let cachedSystem: JSONValue = .array([
                    .object(["type": "text", "text": .string(NativeToolLoop.systemPrompt), "cache_control": cacheControl])
                ])
                var encodedTools = toolSchemas.map(\.anthropicSchema)
                if var lastTool = encodedTools.last?.objectValue {
                    lastTool["cache_control"] = cacheControl
                    encodedTools[encodedTools.count - 1] = .object(lastTool)
                }
                var body: [String: JSONValue] = [
                    "model": .string(model), "max_tokens": .int(maxOutputTokens), "system": cachedSystem,
                    "messages": .array(payloadMessages.map { .object($0) }), "tools": .array(encodedTools),
                ]
                if let temperature = configuration.providers.anthropic.temperature {
                    body["temperature"] = .double(temperature)
                }
                let response = try await request("messages", body, remaining)
                guard let contentBlocks = response["content"]?.arrayValue else {
                    throw AgentError.message("Anthropic returned an incomplete or invalid message response")
                }
                var textParts: [String] = []
                var calls: [NativeToolLoop.ToolCall] = []
                for block in contentBlocks {
                    guard let obj = block.objectValue, let kind = obj["type"]?.stringValue else { continue }
                    if kind == "text", let text = obj["text"]?.stringValue {
                        textParts.append(text)
                    } else if kind == "tool_use" {
                        guard let id = obj["id"]?.stringValue, let name = obj["name"]?.stringValue else {
                            throw AgentError.message("Anthropic returned a malformed tool_use block")
                        }
                        let arguments: NativeToolLoop.ToolCall.Arguments
                        if let input = obj["input"]?.objectValue {
                            arguments = .valid(input)
                        } else if obj["input"] == nil || obj["input"]?.isNull == true {
                            arguments = .valid([:])
                        } else {
                            arguments = .invalid("Expected JSON object for tool input")
                        }
                        calls.append(NativeToolLoop.ToolCall(id: id, name: name, arguments: arguments))
                    }
                }
                let assistantMessage: [String: JSONValue] = ["role": "assistant", "content": .array(contentBlocks)]
                let usage = response["usage"]?.objectValue
                let combinedText = textParts.joined()
                return NativeToolLoop.TurnResponse(
                    assistantMessage: assistantMessage, content: combinedText.isEmpty ? nil : combinedText, toolCalls: calls,
                    inputTokens: usage?["input_tokens"]?.intValue, outputTokens: usage?["output_tokens"]?.intValue,
                    cachedInputTokens: usage?["cache_read_input_tokens"]?.intValue)
            },
            formatToolResults: { results in
                let blocks: [JSONValue] = results.map { call, output in
                    .object(["type": "tool_result", "tool_use_id": .string(call.id ?? call.name), "content": .string(output)])
                }
                return [["role": "user", "content": .array(blocks)]]
            })
    }
}
