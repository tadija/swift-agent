import Foundation
import Synchronization
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Provider-specific streaming decoders (Ollama NDJSON, OpenAI SSE, and Anthropic SSE).
extension HTTPTransport {
    static func postNDJSONStream(
        provider: String, host: String, endpoint: String, body: [String: JSONValue], timeout: TimeInterval,
        configuration: URLSessionConfiguration? = nil, headers: [String: String] = [:], maxRetries: Int = 3,
        baseDelay: TimeInterval = 0.5
    ) async throws -> [String: JSONValue] {
        let base = try validateBaseURL(host, provider: provider)
        let encodedBody = try JSONValue.encodeObject(body)
        let url = base.appendingPathComponent(endpoint)
        return try await withRetry(provider: provider, timeout: timeout, maxRetries: maxRetries, baseDelay: baseDelay) {
            remaining in
            var request = URLRequest(url: url, timeoutInterval: remaining)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (header, value) in headers { request.setValue(value, forHTTPHeaderField: header) }
            request.httpBody = encodedBody
            let resolved = makeSession(for: configuration)
            defer { if resolved.shouldInvalidate { resolved.session.invalidateAndCancel() } }
            return try await streamNDJSON(
                session: resolved.session, configuration: resolved.configuration, request: request, provider: provider,
                host: host, endpoint: endpoint)
        }
    }

    private struct NDJSONAccumulator: Sendable {
        let provider: String
        var content = ""
        var thinking = ""
        var toolCalls: [JSONValue] = []
        var promptEvalCount: Int?
        var evalCount: Int?
        var done = false
        var streamError: String?

        mutating func consumeLine(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            guard let object = try? JSONValue.decodeObject(from: Data(trimmed.utf8)) else {
                if streamError == nil { streamError = "\(provider) returned invalid NDJSON at stream chunk" }
                return nil
            }
            if let error = HTTPTransport.errorDetail(in: object) {
                streamError = error
                return nil
            }
            var emitted: String?
            if let message = object["message"]?.objectValue {
                if let piece = message["content"]?.stringValue, !piece.isEmpty {
                    content += piece
                    emitted = piece
                }
                if let think = message["thinking"]?.stringValue { thinking += think }
                if let calls = message["tool_calls"]?.arrayValue { toolCalls.append(contentsOf: calls) }
            }
            if let count = object["prompt_eval_count"]?.intValue { promptEvalCount = count }
            if let count = object["eval_count"]?.intValue { evalCount = count }
            if object["done"]?.boolValue == true { done = true }
            return emitted
        }
    }

    private static func streamNDJSON(
        session: URLSession, configuration: URLSessionConfiguration, request: URLRequest, provider: String, host: String,
        endpoint: String
    ) async throws -> [String: JSONValue] {
        let onOutput = ExecutionContext.onOutput
        let state = Mutex(NDJSONAccumulator(provider: provider))
        let stream = try await executeLineStream(
            session: session, configuration: configuration, request: request, provider: provider, host: host,
            onLine: { line in
                let delta = state.withLock { $0.consumeLine(line) }
                if let delta { onOutput?(delta) }
            })
        var accumulator = state.withLock { $0 }
        if stream.oversized { accumulator.streamError = "\(provider) returned an oversized stream buffer" }

        if retryableStatusCodes.contains(stream.statusCode) {
            throw RetryableError(
                message: "\(provider) HTTP \(stream.statusCode): \(accumulator.streamError ?? "transient HTTP error")",
                retryAfter: stream.retryAfter)
        }
        if let streamError = accumulator.streamError {
            throw AgentError.message("\(provider) HTTP \(stream.statusCode): \(streamError)")
        }
        guard (200..<300).contains(stream.statusCode) else {
            throw AgentError.message("\(provider) HTTP \(stream.statusCode): request failed")
        }
        guard accumulator.done else {
            throw AgentError.message("\(provider) returned an incomplete or invalid stream at \(endpoint)")
        }
        var message: [String: JSONValue] = ["role": "assistant", "content": .string(accumulator.content)]
        if !accumulator.thinking.isEmpty { message["thinking"] = .string(accumulator.thinking) }
        if !accumulator.toolCalls.isEmpty { message["tool_calls"] = .array(accumulator.toolCalls) }
        var result: [String: JSONValue] = ["done": .bool(true), "message": .object(message)]
        if let promptEvalCount = accumulator.promptEvalCount { result["prompt_eval_count"] = .int(promptEvalCount) }
        if let evalCount = accumulator.evalCount { result["eval_count"] = .int(evalCount) }
        return result
    }

    static func postOpenAISSEStream(
        provider: String, host: String, endpoint: String, body: [String: JSONValue], timeout: TimeInterval,
        configuration: URLSessionConfiguration? = nil, headers: [String: String] = [:], maxRetries: Int = 3,
        baseDelay: TimeInterval = 0.5
    ) async throws -> [String: JSONValue] {
        let base = try validateBaseURL(host, provider: provider)
        let encodedBody = try JSONValue.encodeObject(body)
        let url = base.appendingPathComponent(endpoint)
        return try await withRetry(provider: provider, timeout: timeout, maxRetries: maxRetries, baseDelay: baseDelay) {
            remaining in
            var request = URLRequest(url: url, timeoutInterval: remaining)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            for (header, value) in headers { request.setValue(value, forHTTPHeaderField: header) }
            request.httpBody = encodedBody
            let resolved = makeSession(for: configuration)
            defer { if resolved.shouldInvalidate { resolved.session.invalidateAndCancel() } }
            return try await streamOpenAISSE(
                session: resolved.session, configuration: resolved.configuration, request: request, provider: provider,
                host: host, endpoint: endpoint)
        }
    }

    private struct OpenAISSEAccumulator: Sendable {
        struct PartialToolCall: Sendable {
            var id: String = ""
            var name: String = ""
            var arguments: String = ""
        }

        let provider: String
        var content = ""
        var toolCallsByIndex: [Int: PartialToolCall] = [:]
        var usage: [String: JSONValue]?
        var sawChunk = false
        var streamError: String?

        mutating func consumeLine(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix(":") else { return nil }
            guard trimmed.hasPrefix("data:") else { return nil }
            let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" {
                sawChunk = true
                return nil
            }
            guard let object = try? JSONValue.decodeObject(from: Data(payload.utf8)) else {
                if streamError == nil { streamError = "\(provider) returned invalid SSE JSON chunk" }
                return nil
            }
            if let error = HTTPTransport.errorDetail(in: object) {
                streamError = error
                return nil
            }
            sawChunk = true
            if let usageObj = object["usage"]?.objectValue { usage = usageObj }
            guard let choices = object["choices"]?.arrayValue, let first = choices.first?.objectValue,
                let delta = first["delta"]?.objectValue
            else { return nil }
            var emitted: String?
            if let piece = delta["content"]?.stringValue, !piece.isEmpty {
                content += piece
                emitted = piece
            }
            if let deltaCalls = delta["tool_calls"]?.arrayValue {
                for call in deltaCalls {
                    let index = call["index"]?.intValue ?? toolCallsByIndex.count
                    var partial = toolCallsByIndex[index] ?? PartialToolCall()
                    if let id = call["id"]?.stringValue { partial.id += id }
                    if let fn = call["function"]?.objectValue {
                        if let name = fn["name"]?.stringValue { partial.name += name }
                        if let args = fn["arguments"]?.stringValue { partial.arguments += args }
                    }
                    toolCallsByIndex[index] = partial
                }
            }
            return emitted
        }
    }

    private static func streamOpenAISSE(
        session: URLSession, configuration: URLSessionConfiguration, request: URLRequest, provider: String, host: String,
        endpoint: String
    ) async throws -> [String: JSONValue] {
        struct StreamState: Sendable {
            var acc: OpenAISSEAccumulator
            var rawLines: [String] = []
            var isSSE = false
        }
        let onOutput = ExecutionContext.onOutput
        let state = Mutex(StreamState(acc: OpenAISSEAccumulator(provider: provider)))
        let stream = try await executeLineStream(
            session: session, configuration: configuration, request: request, provider: provider, host: host,
            onResponse: { http in
                let sse = (http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? "").contains("text/event-stream")
                state.withLock { $0.isSSE = sse }
            },
            onLine: { line in
                let delta: String? = state.withLock { s in
                    if !s.isSSE && s.rawLines.isEmpty && !s.acc.sawChunk {
                        if line.hasPrefix("data:") || line.hasPrefix(": ") || line.hasPrefix("event:") { s.isSSE = true }
                    }
                    if s.isSSE { return s.acc.consumeLine(line) }
                    s.rawLines.append(line)
                    return nil
                }
                if let delta { onOutput?(delta) }
            })
        let snapshot = state.withLock { $0 }
        var accumulator = snapshot.acc
        let rawLines = snapshot.rawLines
        let isSSE = snapshot.isSSE
        if stream.oversized { accumulator.streamError = "\(provider) returned an oversized stream buffer" }

        let rawNonSSE = Data(rawLines.joined(separator: "\n").utf8)
        if retryableStatusCodes.contains(stream.statusCode) {
            let detail =
                accumulator.streamError ?? (try? JSONValue.decodeObject(from: rawNonSSE)).flatMap(errorDetail(in:))
                ?? "transient HTTP error"
            throw RetryableError(message: "\(provider) HTTP \(stream.statusCode): \(detail)", retryAfter: stream.retryAfter)
        }
        if !isSSE {
            guard let object = try? JSONValue.decodeObject(from: rawNonSSE) else {
                throw AgentError.message("\(provider) returned invalid JSON at \(endpoint); verify the server base URL")
            }
            let apiError = errorDetail(in: object)
            guard (200..<300).contains(stream.statusCode), apiError == nil else {
                throw AgentError.message("\(provider) HTTP \(stream.statusCode): \(apiError ?? "request failed")")
            }
            return object
        }
        if let streamError = accumulator.streamError {
            throw AgentError.message("\(provider) HTTP \(stream.statusCode): \(streamError)")
        }
        guard (200..<300).contains(stream.statusCode) else {
            throw AgentError.message("\(provider) HTTP \(stream.statusCode): request failed")
        }
        guard accumulator.sawChunk else {
            throw AgentError.message("\(provider) returned an incomplete or invalid SSE stream at \(endpoint)")
        }
        var message: [String: JSONValue] = ["role": "assistant", "content": .string(accumulator.content)]
        if !accumulator.toolCallsByIndex.isEmpty {
            let ordered: [JSONValue] = accumulator.toolCallsByIndex.keys.sorted().map { idx in
                let call = accumulator.toolCallsByIndex[idx]!
                return .object([
                    "id": .string(call.id.isEmpty ? "call_\(idx)" : call.id), "type": "function",
                    "function": .object(["name": .string(call.name), "arguments": .string(call.arguments)]),
                ])
            }
            message["tool_calls"] = .array(ordered)
        }
        var result: [String: JSONValue] = ["choices": .array([.object(["message": .object(message)])])]
        if let usage = accumulator.usage { result["usage"] = .object(usage) }
        return result
    }

    static func postAnthropicSSEStream(
        provider: String, host: String, endpoint: String, body: [String: JSONValue], timeout: TimeInterval,
        configuration: URLSessionConfiguration? = nil, headers: [String: String] = [:], maxRetries: Int = 3,
        baseDelay: TimeInterval = 0.5
    ) async throws -> [String: JSONValue] {
        let base = try validateBaseURL(host, provider: provider)
        let encodedBody = try JSONValue.encodeObject(body)
        let url = base.appendingPathComponent(endpoint)
        return try await withRetry(provider: provider, timeout: timeout, maxRetries: maxRetries, baseDelay: baseDelay) {
            remaining in
            var request = URLRequest(url: url, timeoutInterval: remaining)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            for (header, value) in headers { request.setValue(value, forHTTPHeaderField: header) }
            request.httpBody = encodedBody
            let resolved = makeSession(for: configuration)
            defer { if resolved.shouldInvalidate { resolved.session.invalidateAndCancel() } }
            return try await streamAnthropicSSE(
                session: resolved.session, configuration: resolved.configuration, request: request, provider: provider,
                host: host, endpoint: endpoint)
        }
    }

    private struct AnthropicSSEAccumulator: Sendable {
        enum PartialBlock: Sendable {
            case text(String)
            case thinking(text: String, signature: String)
            case redactedThinking(String)
            case toolUse(id: String, name: String, inputJSON: String, initialInput: [String: JSONValue]?)
        }

        let provider: String
        var blocks: [Int: PartialBlock] = [:]
        var inputTokens: Int?
        var outputTokens: Int?
        var cacheReadInputTokens: Int?
        var sawEvent = false
        var streamError: String?

        mutating func consumeLine(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix(":"), trimmed.hasPrefix("data:") else { return nil }
            let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard let object = try? JSONValue.decodeObject(from: Data(payload.utf8)) else {
                if streamError == nil { streamError = "\(provider) returned invalid SSE JSON chunk" }
                return nil
            }
            if let error = HTTPTransport.errorDetail(in: object) {
                streamError = error
                return nil
            }
            sawEvent = true
            switch object["type"]?.stringValue {
            case "message_start":
                if let usage = object["message"]?["usage"]?.objectValue {
                    if let input = usage["input_tokens"]?.intValue { inputTokens = input }
                    if let output = usage["output_tokens"]?.intValue { outputTokens = output }
                    if let cached = usage["cache_read_input_tokens"]?.intValue { cacheReadInputTokens = cached }
                }
            case "content_block_start":
                let index = object["index"]?.intValue ?? blocks.count
                if let block = object["content_block"]?.objectValue {
                    switch block["type"]?.stringValue {
                    case "text":
                        let initial = block["text"]?.stringValue ?? ""
                        blocks[index] = .text(initial)
                        if !initial.isEmpty { return initial }
                    case "thinking":
                        blocks[index] = .thinking(
                            text: block["thinking"]?.stringValue ?? "", signature: block["signature"]?.stringValue ?? "")
                    case "redacted_thinking": blocks[index] = .redactedThinking(block["data"]?.stringValue ?? "")
                    case "tool_use":
                        let id = block["id"]?.stringValue ?? "tool_\(index)"
                        let name = block["name"]?.stringValue ?? ""
                        let initialInput = block["input"]?.objectValue
                        blocks[index] = .toolUse(id: id, name: name, inputJSON: "", initialInput: initialInput)
                    default: break
                    }
                }
            case "content_block_delta":
                let index = object["index"]?.intValue ?? max(0, blocks.count - 1)
                guard let delta = object["delta"]?.objectValue else { return nil }
                switch delta["type"]?.stringValue {
                case "text_delta":
                    let piece = delta["text"]?.stringValue ?? ""
                    if case .text(let existing) = blocks[index] {
                        blocks[index] = .text(existing + piece)
                    } else {
                        blocks[index] = .text(piece)
                    }
                    if !piece.isEmpty { return piece }
                case "thinking_delta":
                    let piece = delta["thinking"]?.stringValue ?? ""
                    if case .thinking(let existing, let signature) = blocks[index] {
                        blocks[index] = .thinking(text: existing + piece, signature: signature)
                    } else {
                        blocks[index] = .thinking(text: piece, signature: "")
                    }
                case "signature_delta":
                    let piece = delta["signature"]?.stringValue ?? ""
                    if case .thinking(let existing, let signature) = blocks[index] {
                        blocks[index] = .thinking(text: existing, signature: signature + piece)
                    } else {
                        blocks[index] = .thinking(text: "", signature: piece)
                    }
                case "input_json_delta":
                    let partial = delta["partial_json"]?.stringValue ?? ""
                    if case .toolUse(let id, let name, let existing, let initialInput) = blocks[index] {
                        blocks[index] = .toolUse(id: id, name: name, inputJSON: existing + partial, initialInput: initialInput)
                    }
                default: break
                }
            case "message_delta":
                if let usage = object["usage"]?.objectValue {
                    if let output = usage["output_tokens"]?.intValue { outputTokens = output }
                    if let input = usage["input_tokens"]?.intValue { inputTokens = input }
                    if let cached = usage["cache_read_input_tokens"]?.intValue { cacheReadInputTokens = cached }
                }
            case "error": streamError = HTTPTransport.errorDetail(in: object) ?? "Anthropic stream error"
            default: break
            }
            return nil
        }
    }

    private static func streamAnthropicSSE(
        session: URLSession, configuration: URLSessionConfiguration, request: URLRequest, provider: String, host: String,
        endpoint: String
    ) async throws -> [String: JSONValue] {
        struct StreamState: Sendable {
            var acc: AnthropicSSEAccumulator
            var rawLines: [String] = []
            var isSSE = false
        }
        let onOutput = ExecutionContext.onOutput
        let state = Mutex(StreamState(acc: AnthropicSSEAccumulator(provider: provider)))
        let stream = try await executeLineStream(
            session: session, configuration: configuration, request: request, provider: provider, host: host,
            onResponse: { http in
                let sse = (http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? "").contains("text/event-stream")
                state.withLock { $0.isSSE = sse }
            },
            onLine: { line in
                let delta: String? = state.withLock { s in
                    if !s.isSSE && s.rawLines.isEmpty && !s.acc.sawEvent {
                        if line.hasPrefix("event:") || line.hasPrefix("data:") || line.hasPrefix(": ") { s.isSSE = true }
                    }
                    if s.isSSE { return s.acc.consumeLine(line) }
                    s.rawLines.append(line)
                    return nil
                }
                if let delta { onOutput?(delta) }
            })
        let snapshot = state.withLock { $0 }
        var accumulator = snapshot.acc
        let rawLines = snapshot.rawLines
        let isSSE = snapshot.isSSE
        if stream.oversized { accumulator.streamError = "\(provider) returned an oversized stream buffer" }

        let rawNonSSE = Data(rawLines.joined(separator: "\n").utf8)
        if retryableStatusCodes.contains(stream.statusCode) {
            let detail =
                accumulator.streamError ?? (try? JSONValue.decodeObject(from: rawNonSSE)).flatMap(errorDetail(in:))
                ?? "transient HTTP error"
            throw RetryableError(message: "\(provider) HTTP \(stream.statusCode): \(detail)", retryAfter: stream.retryAfter)
        }
        if !isSSE {
            guard let object = try? JSONValue.decodeObject(from: rawNonSSE) else {
                throw AgentError.message("\(provider) returned invalid JSON at \(endpoint); verify the server base URL")
            }
            let apiError = errorDetail(in: object)
            guard (200..<300).contains(stream.statusCode), apiError == nil else {
                throw AgentError.message("\(provider) HTTP \(stream.statusCode): \(apiError ?? "request failed")")
            }
            return object
        }
        if let streamError = accumulator.streamError {
            throw AgentError.message("\(provider) HTTP \(stream.statusCode): \(streamError)")
        }
        guard (200..<300).contains(stream.statusCode) else {
            throw AgentError.message("\(provider) HTTP \(stream.statusCode): request failed")
        }
        guard accumulator.sawEvent else {
            throw AgentError.message("\(provider) returned an incomplete or invalid SSE stream at \(endpoint)")
        }
        let content: [JSONValue] = accumulator.blocks.keys.sorted().map { idx in
            switch accumulator.blocks[idx]! {
            case .text(let text): return .object(["type": "text", "text": .string(text)])
            case .thinking(let text, let signature):
                var block: [String: JSONValue] = ["type": "thinking", "thinking": .string(text)]
                if !signature.isEmpty { block["signature"] = .string(signature) }
                return .object(block)
            case .redactedThinking(let data): return .object(["type": "redacted_thinking", "data": .string(data)])
            case .toolUse(let id, let name, let inputJSON, let initialInput):
                let input: JSONValue
                if !inputJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if let parsed = try? JSONValue.decodeObject(from: Data(inputJSON.utf8)) {
                        input = .object(parsed)
                    } else {
                        input = .string(inputJSON)
                    }
                } else {
                    input = .object(initialInput ?? [:])
                }
                return .object(["type": "tool_use", "id": .string(id), "name": .string(name), "input": input])
            }
        }
        var result: [String: JSONValue] = ["role": "assistant", "content": .array(content)]
        var usage: [String: JSONValue] = [:]
        if let inputTokens = accumulator.inputTokens { usage["input_tokens"] = .int(inputTokens) }
        if let outputTokens = accumulator.outputTokens { usage["output_tokens"] = .int(outputTokens) }
        if let cached = accumulator.cacheReadInputTokens { usage["cache_read_input_tokens"] = .int(cached) }
        if !usage.isEmpty { result["usage"] = .object(usage) }
        return result
    }

    static func postGeminiSSEStream(
        provider: String, host: String, endpoint: String, body: [String: JSONValue], timeout: TimeInterval,
        configuration: URLSessionConfiguration? = nil, headers: [String: String] = [:], maxRetries: Int = 3,
        baseDelay: TimeInterval = 0.5
    ) async throws -> [String: JSONValue] {
        let base = try validateBaseURL(host, provider: provider)
        let encodedBody = try JSONValue.encodeObject(body)
        let url = try resolveEndpointURL(base: base, endpoint: endpoint)
        return try await withRetry(provider: provider, timeout: timeout, maxRetries: maxRetries, baseDelay: baseDelay) {
            remaining in
            var request = URLRequest(url: url, timeoutInterval: remaining)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            for (header, value) in headers { request.setValue(value, forHTTPHeaderField: header) }
            request.httpBody = encodedBody
            let resolved = makeSession(for: configuration)
            defer { if resolved.shouldInvalidate { resolved.session.invalidateAndCancel() } }
            return try await streamGeminiSSE(
                session: resolved.session, configuration: resolved.configuration, request: request, provider: provider,
                host: host, endpoint: endpoint)
        }
    }

    private struct GeminiSSEAccumulator: Sendable {
        let provider: String
        var parts: [JSONValue] = []
        var promptTokenCount: Int?
        var candidatesTokenCount: Int?
        var cachedContentTokenCount: Int?
        var sawChunk = false
        var streamError: String?

        mutating func consumeLine(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix(":"), trimmed.hasPrefix("data:") else { return nil }
            let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard let object = try? JSONValue.decodeObject(from: Data(payload.utf8)) else {
                if streamError == nil { streamError = "\(provider) returned invalid SSE JSON chunk" }
                return nil
            }
            if let error = HTTPTransport.errorDetail(in: object) {
                streamError = error
                return nil
            }
            sawChunk = true
            if let usage = object["usageMetadata"]?.objectValue {
                if let input = usage["promptTokenCount"]?.intValue { promptTokenCount = input }
                if let output = usage["candidatesTokenCount"]?.intValue { candidatesTokenCount = output }
                if let cached = usage["cachedContentTokenCount"]?.intValue { cachedContentTokenCount = cached }
            }
            guard let candidates = object["candidates"]?.arrayValue, let first = candidates.first?.objectValue,
                let content = first["content"]?.objectValue, let chunkParts = content["parts"]?.arrayValue
            else { return nil }
            var emitted = ""
            for part in chunkParts {
                guard let obj = part.objectValue else { continue }
                if let text = obj["text"]?.stringValue, obj["functionCall"] == nil, obj["thought"]?.boolValue != true {
                    if !text.isEmpty { emitted += text }
                    if var last = parts.last?.objectValue, let existing = last["text"]?.stringValue,
                        last["functionCall"] == nil, last["thought"]?.boolValue != true, last["thoughtSignature"] == nil,
                        obj["thoughtSignature"] == nil
                    {
                        last["text"] = .string(existing + text)
                        parts[parts.count - 1] = .object(last)
                    } else {
                        parts.append(part)
                    }
                } else {
                    parts.append(part)
                }
            }
            return emitted.isEmpty ? nil : emitted
        }
    }

    private static func streamGeminiSSE(
        session: URLSession, configuration: URLSessionConfiguration, request: URLRequest, provider: String, host: String,
        endpoint: String
    ) async throws -> [String: JSONValue] {
        struct StreamState: Sendable {
            var acc: GeminiSSEAccumulator
            var rawLines: [String] = []
            var isSSE = false
        }
        let onOutput = ExecutionContext.onOutput
        let state = Mutex(StreamState(acc: GeminiSSEAccumulator(provider: provider)))
        let stream = try await executeLineStream(
            session: session, configuration: configuration, request: request, provider: provider, host: host,
            onResponse: { http in
                let sse = (http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? "").contains("text/event-stream")
                state.withLock { $0.isSSE = sse }
            },
            onLine: { line in
                let delta: String? = state.withLock { s in
                    if !s.isSSE && s.rawLines.isEmpty && !s.acc.sawChunk {
                        if line.hasPrefix("data:") || line.hasPrefix(": ") { s.isSSE = true }
                    }
                    if s.isSSE { return s.acc.consumeLine(line) }
                    s.rawLines.append(line)
                    return nil
                }
                if let delta { onOutput?(delta) }
            })
        let snapshot = state.withLock { $0 }
        var accumulator = snapshot.acc
        let rawLines = snapshot.rawLines
        let isSSE = snapshot.isSSE
        if stream.oversized { accumulator.streamError = "\(provider) returned an oversized stream buffer" }

        let rawNonSSE = Data(rawLines.joined(separator: "\n").utf8)
        if retryableStatusCodes.contains(stream.statusCode) {
            let detail =
                accumulator.streamError ?? (try? JSONValue.decodeObject(from: rawNonSSE)).flatMap(errorDetail(in:))
                ?? "transient HTTP error"
            throw RetryableError(message: "\(provider) HTTP \(stream.statusCode): \(detail)", retryAfter: stream.retryAfter)
        }
        if !isSSE {
            guard let object = try? JSONValue.decodeObject(from: rawNonSSE) else {
                throw AgentError.message("\(provider) returned invalid JSON at \(endpoint); verify the server base URL")
            }
            let apiError = errorDetail(in: object)
            guard (200..<300).contains(stream.statusCode), apiError == nil else {
                throw AgentError.message("\(provider) HTTP \(stream.statusCode): \(apiError ?? "request failed")")
            }
            return object
        }
        if let streamError = accumulator.streamError {
            throw AgentError.message("\(provider) HTTP \(stream.statusCode): \(streamError)")
        }
        guard (200..<300).contains(stream.statusCode) else {
            throw AgentError.message("\(provider) HTTP \(stream.statusCode): request failed")
        }
        guard accumulator.sawChunk else {
            throw AgentError.message("\(provider) returned an incomplete or invalid SSE stream at \(endpoint)")
        }
        var result: [String: JSONValue] = [
            "candidates": .array([.object(["content": .object(["role": "model", "parts": .array(accumulator.parts)])])])
        ]
        var usage: [String: JSONValue] = [:]
        if let input = accumulator.promptTokenCount { usage["promptTokenCount"] = .int(input) }
        if let output = accumulator.candidatesTokenCount { usage["candidatesTokenCount"] = .int(output) }
        if let cached = accumulator.cachedContentTokenCount { usage["cachedContentTokenCount"] = .int(cached) }
        if !usage.isEmpty { result["usageMetadata"] = .object(usage) }
        return result
    }
}
