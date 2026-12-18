import Foundation

/// A native Google Gemini API agent reusing SwiftAgent's workspace tool loop.
struct GeminiAdapter: HarnessAdapter {
    let name = "gemini"
    let configuration: Configuration
    var request: @Sendable (String, [String: JSONValue], TimeInterval) async throws -> [String: JSONValue]

    init(configuration: Configuration) {
        self.configuration = configuration
        self.request = { endpoint, body, timeout in
            var headers = configuration.providers.gemini.headers
            if let key = ProcessInfo.processInfo.environment[configuration.providers.gemini.apiKeyEnv],
                !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                headers["x-goog-api-key"] = key
            }
            return try await HTTPTransport.postGeminiSSEStream(
                provider: "Gemini", host: configuration.providers.gemini.baseURL, endpoint: endpoint, body: body,
                timeout: timeout, headers: headers)
        }
    }

    func detect(in directory: URL) async throws {
        guard let model = configuration.providers.gemini.model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw AgentError.message("Set providers.gemini.model in configuration or pass --gemini-model NAME") }
        let host = URLComponents(string: configuration.providers.gemini.baseURL)?.host?.lowercased() ?? ""
        let isLoopback = ["127.0.0.1", "localhost", "::1"].contains(host)
        let key = ProcessInfo.processInfo.environment[configuration.providers.gemini.apiKeyEnv]?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if !isLoopback && (key == nil || key!.isEmpty) {
            throw AgentError.message("Set \(configuration.providers.gemini.apiKeyEnv) in the environment for Gemini harness")
        }
    }

    static func encodeUserMessage(_ text: String) -> [String: JSONValue] {
        ["role": "user", "parts": .array([.object(["text": .string(text)])])]
    }

    func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult {
        guard let model = configuration.providers.gemini.model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw AgentError.message("Set providers.gemini.model or --gemini-model NAME") }
        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        let endpoint = "models/\(encodedModel):streamGenerateContent?alt=sse"
        return try await NativeToolLoop.run(
            provider: "Gemini", prompt: prompt, cwd: cwd, timeout: timeout, maxTurns: configuration.providers.gemini.maxTurns,
            contextLength: configuration.providers.gemini.contextLength, configuration: configuration,
            includeSystemMessageInHistory: false, initialUserMessage: Self.encodeUserMessage(prompt),
            sendTurn: { payloadMessages, toolSchemas, remaining in
                var body: [String: JSONValue] = [
                    "systemInstruction": .object(["parts": .array([.object(["text": .string(NativeToolLoop.systemPrompt)])])]),
                    "contents": .array(payloadMessages.map { .object($0) }),
                    "tools": .array([.object(["functionDeclarations": .array(toolSchemas.map(\.geminiSchema))])]),
                ]
                if let temperature = configuration.providers.gemini.temperature {
                    body["generationConfig"] = .object(["temperature": .double(temperature)])
                }
                let response = try await request(endpoint, body, remaining)
                guard let candidates = response["candidates"]?.arrayValue, let first = candidates.first?.objectValue,
                    let content = first["content"]?.objectValue, let parts = content["parts"]?.arrayValue
                else { throw AgentError.message("Gemini returned an incomplete or invalid generateContent response") }
                var textParts: [String] = []
                var calls: [NativeToolLoop.ToolCall] = []
                for (index, part) in parts.enumerated() {
                    guard let obj = part.objectValue else { continue }
                    if let text = obj["text"]?.stringValue { textParts.append(text) }
                    if let functionCall = obj["functionCall"]?.objectValue {
                        guard let name = functionCall["name"]?.stringValue else {
                            throw AgentError.message("Gemini returned a malformed functionCall part")
                        }
                        let arguments: NativeToolLoop.ToolCall.Arguments
                        if let args = functionCall["args"]?.objectValue {
                            arguments = .valid(args)
                        } else if functionCall["args"] == nil || functionCall["args"]?.isNull == true {
                            arguments = .valid([:])
                        } else {
                            arguments = .invalid("Expected JSON object for tool arguments")
                        }
                        let id = functionCall["id"]?.stringValue ?? "call_\(index)"
                        calls.append(NativeToolLoop.ToolCall(id: id, name: name, arguments: arguments))
                    }
                }
                let assistantMessage: [String: JSONValue] = ["role": "model", "parts": .array(parts)]
                let usage = response["usageMetadata"]?.objectValue
                let combinedText = textParts.joined()
                return NativeToolLoop.TurnResponse(
                    assistantMessage: assistantMessage, content: combinedText.isEmpty ? nil : combinedText, toolCalls: calls,
                    inputTokens: usage?["promptTokenCount"]?.intValue, outputTokens: usage?["candidatesTokenCount"]?.intValue,
                    cachedInputTokens: usage?["cachedContentTokenCount"]?.intValue)
            },
            formatToolResults: { results in
                let parts: [JSONValue] = results.map { call, output in
                    var responseObj: [String: JSONValue] = [
                        "name": .string(call.name), "response": .object(["result": .string(output)]),
                    ]
                    if let id = call.id { responseObj["id"] = .string(id) }
                    return .object(["functionResponse": .object(responseObj)])
                }
                return [["role": "user", "parts": .array(parts)]]
            })
    }
}
