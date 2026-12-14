import Foundation

/// An in-process agent: Ollama supplies tool calls; engine executes worktree tools.
struct OllamaAdapter: HarnessAdapter {
    let name = "ollama"
    let configuration: Configuration
    var request: @Sendable (String, [String: Any], TimeInterval) async throws -> [String: Any]

    init(configuration: Configuration) {
        self.configuration = configuration
        self.request = { endpoint, body, timeout in
            if endpoint == "api/chat" {
                var streamingBody = body
                streamingBody["stream"] = true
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
                "Set harness.ollama.model in configuration or pass --ollama-model NAME (use an installed tool-capable model)")
        }
        let info = try await request("api/show", ["model": model], 10)
        guard (info["capabilities"] as? [String])?.contains("tools") == true else {
            throw AgentError.message(
                "Ollama model \(model) does not advertise tool support; choose a tool-capable model and update Ollama if needed"
            )
        }
    }

    func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult {
        guard let model = configuration.providers.ollama.model else {
            throw AgentError.message("Set harness.ollama.model or --ollama-model NAME")
        }
        return try await NativeToolLoop.run(
            provider: "Ollama", prompt: prompt, cwd: cwd, timeout: timeout, maxTurns: configuration.providers.ollama.maxTurns,
            contextLength: configuration.providers.ollama.contextLength, configuration: configuration,
            sendTurn: { payloadMessages, toolSchemas, remaining in
                let response = try await request(
                    "api/chat",
                    [
                        "model": model, "messages": payloadMessages, "tools": toolSchemas, "stream": false,
                        "options": ["num_ctx": configuration.providers.ollama.contextLength],
                    ], remaining)
                guard response["done"] as? Bool == true, let message = response["message"] as? [String: Any],
                    message["role"] as? String == "assistant"
                else { throw AgentError.message("Ollama returned an incomplete or invalid chat response") }
                if let rawCalls = message["tool_calls"], !(rawCalls is NSNull), !(rawCalls is [[String: Any]]) {
                    throw AgentError.message("Ollama returned invalid tool calls")
                }
                let rawCalls = message["tool_calls"] as? [[String: Any]] ?? []
                let calls: [NativeToolLoop.ToolCall] = try rawCalls.map { call in
                    guard let function = call["function"] as? [String: Any], let name = function["name"] as? String,
                        let arguments = function["arguments"] as? [String: Any]
                    else { throw AgentError.message("Ollama returned a malformed tool call") }
                    return NativeToolLoop.ToolCall(id: nil, name: name, arguments: .valid(arguments))
                }
                return NativeToolLoop.TurnResponse(
                    assistantMessage: message, content: message["content"] as? String, toolCalls: calls,
                    inputTokens: response["prompt_eval_count"] as? Int, outputTokens: response["eval_count"] as? Int)
            }, formatToolMessage: { call, output in ["role": "tool", "tool_name": call.name, "content": output] })
    }
}
