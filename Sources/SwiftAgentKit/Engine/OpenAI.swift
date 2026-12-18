import Foundation
import Synchronization

/// An OpenAI-compatible HTTP chat-completions agent reusing SwiftAgent's workspace tool loop.
struct OpenAIAdapter: HarnessAdapter {
    let name = "openai"
    let configuration: Configuration
    var request: @Sendable (String, [String: JSONValue], TimeInterval) async throws -> [String: JSONValue]

    init(configuration: Configuration) {
        self.configuration = configuration
        let includeStreamOptions = Mutex(true)
        self.request = { endpoint, body, timeout in
            var headers = configuration.providers.openai.headers
            if let key = ProcessInfo.processInfo.environment[configuration.providers.openai.apiKeyEnv],
                !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                headers["Authorization"] = "Bearer " + key
            }
            var streamingBody = body
            streamingBody["stream"] = .bool(true)
            let sentStreamOptions = includeStreamOptions.withLock { $0 }
            if sentStreamOptions { streamingBody["stream_options"] = .object(["include_usage": .bool(true)]) }
            do {
                return try await HTTPTransport.postOpenAISSEStream(
                    provider: "OpenAI", host: configuration.providers.openai.baseURL, endpoint: endpoint, body: streamingBody,
                    timeout: timeout, headers: headers)
            } catch {
                // Some OpenAI-compatible servers reject `stream_options` with HTTP 400; fall back only for parameter errors.
                guard sentStreamOptions, Self.shouldRetryWithoutStreamOptions(for: error) else { throw error }
                includeStreamOptions.withLock { $0 = false }
                streamingBody.removeValue(forKey: "stream_options")
                return try await HTTPTransport.postOpenAISSEStream(
                    provider: "OpenAI", host: configuration.providers.openai.baseURL, endpoint: endpoint, body: streamingBody,
                    timeout: timeout, headers: headers)
            }
        }
    }

    static func shouldRetryWithoutStreamOptions(for error: Error) -> Bool {
        let text = String(describing: error).lowercased()
        guard text.contains("http 400") else { return false }
        return ["stream_options", "unknown", "unrecognized", "unsupported", "extra_forbidden", "not allowed"].contains {
            text.contains($0)
        }
    }

    func detect(in directory: URL) async throws {
        guard let model = configuration.providers.openai.model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw AgentError.message("Set providers.openai.model in configuration or pass --openai-model NAME") }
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
        else { throw AgentError.message("Set providers.openai.model or --openai-model NAME") }
        return try await NativeToolLoop.run(
            provider: "OpenAI", prompt: prompt, cwd: cwd, timeout: timeout, maxTurns: configuration.providers.openai.maxTurns,
            contextLength: configuration.providers.openai.contextLength, configuration: configuration,
            sendTurn: { payloadMessages, toolSchemas, remaining in
                var body: [String: JSONValue] = [
                    "model": .string(model), "messages": .array(payloadMessages.map { .object($0) }),
                    "tools": .array(toolSchemas.map(\.openAISchema)),
                ]
                if let temperature = configuration.providers.openai.temperature { body["temperature"] = .double(temperature) }
                let response = try await request("chat/completions", body, remaining)
                guard let choices = response["choices"]?.arrayValue, let first = choices.first?.objectValue,
                    let message = first["message"]?.objectValue, message["role"]?.stringValue == "assistant"
                else { throw AgentError.message("OpenAI endpoint returned an incomplete or invalid chat response") }
                let rawCalls: [JSONValue]
                if let rawValue = message["tool_calls"], !rawValue.isNull {
                    guard let array = rawValue.arrayValue else {
                        throw AgentError.message("OpenAI endpoint returned invalid tool calls")
                    }
                    rawCalls = array
                } else {
                    rawCalls = []
                }
                let calls: [NativeToolLoop.ToolCall] = try rawCalls.map { call in
                    guard let function = call["function"]?.objectValue, let name = function["name"]?.stringValue else {
                        throw AgentError.message("OpenAI endpoint returned a malformed tool call")
                    }
                    let callID = call["id"]?.stringValue
                    let arguments: NativeToolLoop.ToolCall.Arguments
                    if let rawDict = function["arguments"]?.objectValue {
                        arguments = .valid(rawDict)
                    } else if let rawJSON = function["arguments"]?.stringValue {
                        if let parsed = try? JSONValue.decodeObject(from: Data(rawJSON.utf8)) {
                            arguments = .valid(parsed)
                        } else {
                            arguments = .invalid("Invalid JSON tool arguments")
                        }
                    } else {
                        throw AgentError.message("OpenAI endpoint returned malformed tool arguments")
                    }
                    return NativeToolLoop.ToolCall(id: callID ?? name, name: name, arguments: arguments)
                }
                let usage = response["usage"]?.objectValue
                return NativeToolLoop.TurnResponse(
                    assistantMessage: message, content: message["content"]?.stringValue, toolCalls: calls,
                    inputTokens: usage?["prompt_tokens"]?.intValue, outputTokens: usage?["completion_tokens"]?.intValue,
                    cachedInputTokens: usage?["prompt_tokens_details"]?["cached_tokens"]?.intValue)
            },
            formatToolResults: { results in
                results.map { call, output in
                    var message: [String: JSONValue] = ["role": "tool", "content": .string(output)]
                    if let callID = call.id { message["tool_call_id"] = .string(callID) }
                    return message
                }
            })
    }
}
