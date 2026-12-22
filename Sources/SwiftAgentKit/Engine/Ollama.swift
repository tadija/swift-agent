import Foundation

/// An in-process agent: Ollama supplies tool calls; engine executes worktree tools.
struct OllamaAdapter: HarnessAdapter {
    let name = "ollama"
    let configuration: Configuration
    var request: @Sendable (String, [String: JSONValue], TimeInterval) async throws -> [String: JSONValue]

    init(configuration: Configuration) {
        self.configuration = configuration
        self.request = { endpoint, body, timeout in
            if endpoint == "api/chat" {
                var streamingBody = body
                if streamingBody["stream"] == nil { streamingBody["stream"] = .bool(true) }
                return try await HTTPTransport.postNDJSONStream(
                    provider: "Ollama", host: configuration.providers.ollama.host, endpoint: endpoint, body: streamingBody,
                    timeout: timeout)
            }
            return try await HTTPTransport.post(
                provider: "Ollama", host: configuration.providers.ollama.host, endpoint: endpoint, body: body, timeout: timeout)
        }
    }

    func detect(in directory: URL) async throws {
        guard let model = configuration.providers.ollama.model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw AgentError.message(
                "Set providers.ollama.model in configuration or pass --ollama-model NAME (use an installed tool-capable model)")
        }
        let info = try await request("api/show", ["model": .string(model)], 10)
        let capabilities = info["capabilities"]?.arrayValue?.compactMap(\.stringValue) ?? []
        guard capabilities.contains("tools") else {
            throw AgentError.message(
                "Ollama model \(model) does not advertise tool support; choose a tool-capable model and update Ollama if needed"
            )
        }
    }

    func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult {
        guard let model = configuration.providers.ollama.model else {
            throw AgentError.message("Set providers.ollama.model or --ollama-model NAME")
        }
        return try await NativeToolLoop.run(
            provider: "Ollama", prompt: prompt, cwd: cwd, timeout: timeout, maxTurns: configuration.providers.ollama.maxTurns,
            contextLength: configuration.providers.ollama.contextLength, configuration: configuration,
            sendTurn: { payloadMessages, toolSchemas, remaining in
                var options: [String: JSONValue] = ["num_ctx": .int(configuration.providers.ollama.contextLength)]
                if let temperature = configuration.providers.ollama.temperature {
                    options["temperature"] = .double(temperature)
                }
                var body: [String: JSONValue] = [
                    "model": .string(model), "messages": .array(payloadMessages.map { .object($0) }), "stream": .bool(true),
                    "options": .object(options),
                ]
                if !toolSchemas.isEmpty { body["tools"] = .array(toolSchemas.map(\.openAISchema)) }
                let response = try await request("api/chat", body, remaining)
                guard response["done"]?.boolValue == true, let message = response["message"]?.objectValue,
                    message["role"]?.stringValue == "assistant"
                else { throw AgentError.message("Ollama returned an incomplete or invalid chat response") }
                let rawCalls: [JSONValue]
                if let rawValue = message["tool_calls"], !rawValue.isNull {
                    guard let array = rawValue.arrayValue else {
                        throw AgentError.message("Ollama returned invalid tool calls")
                    }
                    rawCalls = array
                } else {
                    rawCalls = []
                }
                let calls: [NativeToolLoop.ToolCall] = try rawCalls.map { call in
                    guard let function = call["function"]?.objectValue, let name = function["name"]?.stringValue,
                        let arguments = function["arguments"]?.objectValue
                    else { throw AgentError.message("Ollama returned a malformed tool call") }
                    return NativeToolLoop.ToolCall(id: nil, name: name, arguments: .valid(arguments))
                }
                return NativeToolLoop.TurnResponse(
                    assistantMessage: message, content: message["content"]?.stringValue, toolCalls: calls,
                    inputTokens: response["prompt_eval_count"]?.intValue, outputTokens: response["eval_count"]?.intValue)
            },
            formatToolResults: { results in
                results.map { call, output in ["role": "tool", "tool_name": .string(call.name), "content": .string(output)] }
            })
    }
}
