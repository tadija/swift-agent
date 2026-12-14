import Foundation

/// An OpenAI-compatible HTTP chat-completions agent reusing SwiftAgent's workspace tool loop.
struct OpenAIAdapter: HarnessAdapter {
    let name = "openai"
    let configuration: Configuration
    var request: @Sendable (String, [String: Any], TimeInterval) async throws -> [String: Any]

    init(configuration: Configuration) {
        self.configuration = configuration
        self.request = { endpoint, body, timeout in
            var headers: [String: String] = [:]
            if let key = ProcessInfo.processInfo.environment[configuration.providers.openai.apiKeyEnv],
                !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                headers["Authorization"] = "Bearer " + key
            }
            var streamingBody = body
            streamingBody["stream"] = true
            streamingBody["stream_options"] = ["include_usage": true]
            return try await HTTPTransport.postOpenAISSEStream(
                provider: "OpenAI", host: configuration.providers.openai.baseURL, endpoint: endpoint, body: streamingBody,
                timeout: timeout, headers: headers)
        }
    }

    func detect(in directory: URL) async throws {
        guard let model = configuration.providers.openai.model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw AgentError.message("Set harness.openai.model in configuration or pass --openai-model NAME") }
        let host = URLComponents(string: configuration.providers.openai.baseURL)?.host?.lowercased() ?? ""
        let isLoopback = ["127.0.0.1", "localhost", "::1"].contains(host)
        let key = ProcessInfo.processInfo.environment[configuration.providers.openai.apiKeyEnv]?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if !isLoopback && (key == nil || key!.isEmpty) {
            throw AgentError.message("Set \(configuration.providers.openai.apiKeyEnv) in the environment for OpenAI harness")
        }
    }

    func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult {
        guard let model = configuration.providers.openai.model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw AgentError.message("Set harness.openai.model or --openai-model NAME") }
        return try await NativeToolLoop.run(
            provider: "OpenAI", prompt: prompt, cwd: cwd, timeout: timeout, maxTurns: configuration.providers.openai.maxTurns,
            contextLength: configuration.providers.openai.contextLength, configuration: configuration,
            sendTurn: { payloadMessages, toolSchemas, remaining in
                let response = try await request(
                    "chat/completions", ["model": model, "messages": payloadMessages, "tools": toolSchemas], remaining)
                guard let choices = response["choices"] as? [[String: Any]], let first = choices.first,
                    let message = first["message"] as? [String: Any], message["role"] as? String == "assistant"
                else { throw AgentError.message("OpenAI endpoint returned an incomplete or invalid chat response") }
                if let rawCalls = message["tool_calls"], !(rawCalls is NSNull), !(rawCalls is [[String: Any]]) {
                    throw AgentError.message("OpenAI endpoint returned invalid tool calls")
                }
                let rawCalls = message["tool_calls"] as? [[String: Any]] ?? []
                let calls: [NativeToolLoop.ToolCall] = try rawCalls.map { call in
                    guard let function = call["function"] as? [String: Any], let name = function["name"] as? String else {
                        throw AgentError.message("OpenAI endpoint returned a malformed tool call")
                    }
                    let callID = call["id"] as? String
                    let arguments: NativeToolLoop.ToolCall.Arguments
                    if let rawDict = function["arguments"] as? [String: Any] {
                        arguments = .valid(rawDict)
                    } else if let rawJSON = function["arguments"] as? String {
                        if let parsed = try? JSONSerialization.jsonObject(with: Data(rawJSON.utf8)) as? [String: Any] {
                            arguments = .valid(parsed)
                        } else {
                            arguments = .invalid("Invalid JSON tool arguments")
                        }
                    } else {
                        throw AgentError.message("OpenAI endpoint returned malformed tool arguments")
                    }
                    return NativeToolLoop.ToolCall(id: callID ?? name, name: name, arguments: arguments)
                }
                let usage = response["usage"] as? [String: Any]
                return NativeToolLoop.TurnResponse(
                    assistantMessage: message, content: message["content"] as? String, toolCalls: calls,
                    inputTokens: usage?["prompt_tokens"] as? Int, outputTokens: usage?["completion_tokens"] as? Int)
            },
            formatToolMessage: { call, output in
                var message: [String: Any] = ["role": "tool", "content": output]
                if let callID = call.id { message["tool_call_id"] = callID }
                return message
            })
    }
}
