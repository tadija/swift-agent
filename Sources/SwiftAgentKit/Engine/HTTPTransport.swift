import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Sendable wrapper for immutable JSON object trees decoded via `JSONSerialization`.
struct JSONObjectBox: @unchecked Sendable { let value: [String: Any] }

/// Shared native async HTTP JSON and streaming transport for model harnesses with retry/backoff.
enum HTTPTransport {
    private static let retryableStatusCodes: Set<Int> = [408, 429, 500, 502, 503, 504]

    private struct RetryableError: Error {
        let message: String
        let retryAfter: TimeInterval?
    }

    static func validateBaseURL(_ host: String, provider: String) throws -> URL {
        guard let base = URL(string: host), ["http", "https"].contains(base.scheme), base.host != nil else {
            throw AgentError.message("\(provider) host URL must be an HTTP(S) URL")
        }
        return base
    }

    private static func retryAfterDelay(from response: HTTPURLResponse) -> TimeInterval? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
            let seconds = Double(raw), seconds.isFinite, seconds >= 0
        else { return nil }
        return min(seconds, 30)
    }

    private static func sleepWithCancellation(delay: TimeInterval, deadline: TimeInterval, provider: String) async throws {
        let target = min(ProcessInfo.processInfo.systemUptime + delay, deadline)
        while ProcessInfo.processInfo.systemUptime < target {
            if ExecutionContext.isCancellationRequested { throw AgentError.message("\(provider) request cancelled") }
            let remaining = target - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { break }
            let slice = min(0.05, remaining)
            do { try await Task.sleep(nanoseconds: UInt64(slice * 1_000_000_000)) } catch {
                throw AgentError.message("\(provider) request cancelled")
            }
        }
        if ExecutionContext.isCancellationRequested { throw AgentError.message("\(provider) request cancelled") }
        if ProcessInfo.processInfo.systemUptime >= deadline { throw AgentError.message("\(provider) request timed out") }
    }

    private static func withRetry<T: Sendable>(
        provider: String, timeout: TimeInterval, maxRetries: Int, baseDelay: TimeInterval,
        operation: @escaping @Sendable (_ remaining: TimeInterval) async throws -> T
    ) async throws -> T {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var attempt = 0
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw AgentError.message("\(provider) request timed out") }
            if ExecutionContext.isCancellationRequested { throw AgentError.message("\(provider) request cancelled") }
            do {
                return try await withDeadlineAndCancellation(
                    provider: provider, remaining: remaining, operation: { try await operation(remaining) })
            } catch let retryable as RetryableError {
                guard attempt < maxRetries else { throw AgentError.message(retryable.message) }
                let backoff = retryable.retryAfter ?? min(baseDelay * pow(2.0, Double(attempt)), 10.0)
                attempt += 1
                guard ProcessInfo.processInfo.systemUptime + backoff < deadline else {
                    throw AgentError.message(retryable.message)
                }
                try await sleepWithCancellation(delay: backoff, deadline: deadline, provider: provider)
            }
        }
    }

    private static func withDeadlineAndCancellation<T: Sendable>(
        provider: String, remaining: TimeInterval, operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let deadline = ProcessInfo.processInfo.systemUptime + remaining
        let work = Task { try await operation() }
        let watchdog = Task {
            while !Task.isCancelled {
                if ExecutionContext.isCancellationRequested || ProcessInfo.processInfo.systemUptime >= deadline {
                    work.cancel()
                    return
                }
                let left = deadline - ProcessInfo.processInfo.systemUptime
                if left <= 0 {
                    work.cancel()
                    return
                }
                try? await Task.sleep(nanoseconds: UInt64(min(0.05, left) * 1_000_000_000))
            }
        }
        defer { watchdog.cancel() }
        return try await withTaskCancellationHandler {
            do { return try await work.value } catch {
                if ExecutionContext.isCancellationRequested || Task.isCancelled {
                    throw AgentError.message("\(provider) request cancelled")
                }
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    throw AgentError.message("\(provider) request timed out")
                }
                throw error
            }
        } onCancel: {
            work.cancel()
            watchdog.cancel()
        }
    }

    private static func errorDetail(in object: [String: Any]) -> String? {
        guard let error = object["error"], !(error is NSNull) else { return nil }
        return String(describing: error)
    }

    private static func decodeJSONPostResponse(
        data: Data, response: URLResponse, provider: String, endpoint: String
    ) throws -> JSONObjectBox {
        guard data.count <= 4_194_304, let http = response as? HTTPURLResponse else {
            throw AgentError.message("\(provider) returned an invalid or oversized response")
        }
        if retryableStatusCodes.contains(http.statusCode) {
            let detail =
                ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]).flatMap(errorDetail(in:))
                ?? "transient HTTP error"
            throw RetryableError(
                message: "\(provider) HTTP \(http.statusCode): \(detail)", retryAfter: retryAfterDelay(from: http))
        }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw AgentError.message("\(provider) returned invalid JSON at \(endpoint); verify the server base URL")
        }
        let apiError = errorDetail(in: object)
        guard (200..<300).contains(http.statusCode), apiError == nil else {
            throw AgentError.message("\(provider) HTTP \(http.statusCode): \(apiError ?? "request failed")")
        }
        return JSONObjectBox(value: object)
    }

    static func post(
        provider: String, host: String, endpoint: String, body: [String: Any], timeout: TimeInterval,
        configuration: URLSessionConfiguration = .ephemeral, headers: [String: String] = [:], maxRetries: Int = 3,
        baseDelay: TimeInterval = 0.5
    ) async throws -> [String: Any] {
        let base = try validateBaseURL(host, provider: provider)
        let encodedBody = try JSONSerialization.data(withJSONObject: body)
        let url = base.appendingPathComponent(endpoint)
        let box = try await withRetry(provider: provider, timeout: timeout, maxRetries: maxRetries, baseDelay: baseDelay) {
            remaining in
            var request = URLRequest(url: url, timeoutInterval: remaining)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (header, value) in headers { request.setValue(value, forHTTPHeaderField: header) }
            request.httpBody = encodedBody
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await fetchData(session: session, request: request, configuration: configuration)
            } catch {
                if ExecutionContext.isCancellationRequested || Task.isCancelled {
                    throw AgentError.message("\(provider) request cancelled")
                }
                throw AgentError.message("Cannot reach \(provider) at \(host): \(error.localizedDescription)")
            }
            return try decodeJSONPostResponse(data: data, response: response, provider: provider, endpoint: endpoint)
        }
        return box.value
    }

    private static func fetchData(
        session: URLSession, request: URLRequest, configuration: URLSessionConfiguration, maxBytes: Int = 8_388_608
    ) async throws -> (Data, URLResponse) {
        #if !canImport(FoundationNetworking)
            _ = (configuration, maxBytes)
            return try await session.data(for: request)
        #else
            _ = session
            final class Delegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
                let maxBytes: Int
                let lock = NSLock()
                var response: URLResponse?
                var buffer = Data()
                var oversized = false
                var cancelled = false
                var continuation: CheckedContinuation<(Data, URLResponse), Error>?
                var task: URLSessionDataTask?
                init(maxBytes: Int) { self.maxBytes = maxBytes }

                func resumeOnce(_ result: Result<(Data, URLResponse), Error>) {
                    lock.lock()
                    let cont = continuation
                    continuation = nil
                    lock.unlock()
                    cont?.resume(with: result)
                }

                func urlSession(
                    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
                ) {
                    lock.lock()
                    self.response = response
                    lock.unlock()
                    completionHandler(.allow)
                }

                func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
                    lock.lock()
                    let exceeds = buffer.count + data.count > maxBytes
                    if exceeds { oversized = true } else { buffer.append(data) }
                    lock.unlock()
                    if exceeds { dataTask.cancel() }
                }

                func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                    lock.lock()
                    let resp = response
                    let data = buffer
                    let wasOversized = oversized
                    lock.unlock()
                    if wasOversized {
                        resumeOnce(.failure(AgentError.message("HTTP response exceeded size limit")))
                    } else if let error {
                        resumeOnce(.failure(error))
                    } else if let resp {
                        resumeOnce(.success((data, resp)))
                    } else {
                        resumeOnce(.failure(AgentError.message("Empty HTTP response")))
                    }
                }
            }

            let delegate = Delegate(maxBytes: maxBytes)
            let delegateSession = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            defer { delegateSession.invalidateAndCancel() }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    delegate.lock.lock()
                    if delegate.cancelled {
                        delegate.lock.unlock()
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    delegate.continuation = continuation
                    let task = delegateSession.dataTask(with: request)
                    delegate.task = task
                    delegate.lock.unlock()
                    task.resume()
                }
            } onCancel: {
                delegate.lock.lock()
                delegate.cancelled = true
                let task = delegate.task
                delegate.lock.unlock()
                task?.cancel()
            }
        #endif
    }

    static func postNDJSONStream(
        provider: String, host: String, endpoint: String, body: [String: Any], timeout: TimeInterval,
        configuration: URLSessionConfiguration = .ephemeral, headers: [String: String] = [:], maxRetries: Int = 3,
        baseDelay: TimeInterval = 0.5
    ) async throws -> [String: Any] {
        let base = try validateBaseURL(host, provider: provider)
        let encodedBody = try JSONSerialization.data(withJSONObject: body)
        let url = base.appendingPathComponent(endpoint)
        let box = try await withRetry(provider: provider, timeout: timeout, maxRetries: maxRetries, baseDelay: baseDelay) {
            remaining in
            var request = URLRequest(url: url, timeoutInterval: remaining)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (header, value) in headers { request.setValue(value, forHTTPHeaderField: header) }
            request.httpBody = encodedBody
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            return try await streamNDJSON(
                session: session, configuration: configuration, request: request, provider: provider, host: host,
                endpoint: endpoint)
        }
        return box.value
    }

    private struct NDJSONAccumulator {
        let provider: String
        var content = ""
        var thinking = ""
        var toolCalls: [[String: Any]] = []
        var promptEvalCount: Int?
        var evalCount: Int?
        var done = false
        var streamError: String?

        mutating func consumeLine(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            guard let object = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] else {
                if streamError == nil { streamError = "\(provider) returned invalid NDJSON at stream chunk" }
                return
            }
            if let error = HTTPTransport.errorDetail(in: object) {
                streamError = error
                return
            }
            if let message = object["message"] as? [String: Any] {
                if let piece = message["content"] as? String { content += piece }
                if let think = message["thinking"] as? String { thinking += think }
                if let calls = message["tool_calls"] as? [[String: Any]] { toolCalls.append(contentsOf: calls) }
            }
            if let count = object["prompt_eval_count"] as? Int { promptEvalCount = count }
            if let count = object["eval_count"] as? Int { evalCount = count }
            if object["done"] as? Bool == true { done = true }
        }
    }

    private static func streamNDJSON(
        session: URLSession, configuration: URLSessionConfiguration, request: URLRequest, provider: String, host: String,
        endpoint: String
    ) async throws -> JSONObjectBox {
        var accumulator = NDJSONAccumulator(provider: provider)

        let statusCode: Int
        let retryAfter: TimeInterval?
        #if !canImport(FoundationNetworking)
            _ = configuration
            let bytes: URLSession.AsyncBytes
            let response: URLResponse
            do { (bytes, response) = try await session.bytes(for: request) } catch {
                if ExecutionContext.isCancellationRequested || Task.isCancelled {
                    throw AgentError.message("\(provider) request cancelled")
                }
                throw AgentError.message("Cannot reach \(provider) at \(host): \(error.localizedDescription)")
            }
            guard let http = response as? HTTPURLResponse else {
                throw AgentError.message("\(provider) returned an invalid response")
            }
            statusCode = http.statusCode
            retryAfter = retryAfterDelay(from: http)
            var totalBytes = 0
            do {
                for try await line in bytes.lines {
                    totalBytes += line.utf8.count
                    if totalBytes > 8_388_608 {
                        accumulator.streamError = "\(provider) returned an oversized stream buffer"
                        break
                    }
                    accumulator.consumeLine(line)
                }
            } catch {
                if ExecutionContext.isCancellationRequested || Task.isCancelled {
                    throw AgentError.message("\(provider) request cancelled")
                }
                throw AgentError.message("Cannot reach \(provider) at \(host): \(error.localizedDescription)")
            }
        #else
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await fetchData(session: session, request: request, configuration: configuration)
            } catch {
                if ExecutionContext.isCancellationRequested || Task.isCancelled {
                    throw AgentError.message("\(provider) request cancelled")
                }
                throw AgentError.message("Cannot reach \(provider) at \(host): \(error.localizedDescription)")
            }
            guard let http = response as? HTTPURLResponse else {
                throw AgentError.message("\(provider) returned an invalid response")
            }
            statusCode = http.statusCode
            retryAfter = retryAfterDelay(from: http)
            if data.count > 8_388_608 {
                accumulator.streamError = "\(provider) returned an oversized stream buffer"
            } else {
                for line in String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false) {
                    accumulator.consumeLine(String(line))
                }
            }
        #endif

        if retryableStatusCodes.contains(statusCode) {
            throw RetryableError(
                message: "\(provider) HTTP \(statusCode): \(accumulator.streamError ?? "transient HTTP error")",
                retryAfter: retryAfter)
        }
        if let streamError = accumulator.streamError {
            throw AgentError.message("\(provider) HTTP \(statusCode): \(streamError)")
        }
        guard (200..<300).contains(statusCode) else {
            throw AgentError.message("\(provider) HTTP \(statusCode): request failed")
        }
        guard accumulator.done else {
            throw AgentError.message("\(provider) returned an incomplete or invalid stream at \(endpoint)")
        }
        var message: [String: Any] = ["role": "assistant", "content": accumulator.content]
        if !accumulator.thinking.isEmpty { message["thinking"] = accumulator.thinking }
        if !accumulator.toolCalls.isEmpty { message["tool_calls"] = accumulator.toolCalls }
        var result: [String: Any] = ["done": true, "message": message]
        if let promptEvalCount = accumulator.promptEvalCount { result["prompt_eval_count"] = promptEvalCount }
        if let evalCount = accumulator.evalCount { result["eval_count"] = evalCount }
        return JSONObjectBox(value: result)
    }

    static func postOpenAISSEStream(
        provider: String, host: String, endpoint: String, body: [String: Any], timeout: TimeInterval,
        configuration: URLSessionConfiguration = .ephemeral, headers: [String: String] = [:], maxRetries: Int = 3,
        baseDelay: TimeInterval = 0.5
    ) async throws -> [String: Any] {
        let base = try validateBaseURL(host, provider: provider)
        let encodedBody = try JSONSerialization.data(withJSONObject: body)
        let url = base.appendingPathComponent(endpoint)
        let box = try await withRetry(provider: provider, timeout: timeout, maxRetries: maxRetries, baseDelay: baseDelay) {
            remaining in
            var request = URLRequest(url: url, timeoutInterval: remaining)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            for (header, value) in headers { request.setValue(value, forHTTPHeaderField: header) }
            request.httpBody = encodedBody
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            return try await streamOpenAISSE(
                session: session, configuration: configuration, request: request, provider: provider, host: host,
                endpoint: endpoint)
        }
        return box.value
    }

    private struct OpenAISSEAccumulator {
        struct PartialToolCall {
            var id: String = ""
            var name: String = ""
            var arguments: String = ""
        }

        let provider: String
        var content = ""
        var toolCallsByIndex: [Int: PartialToolCall] = [:]
        var usage: [String: Any]?
        var sawChunk = false
        var streamError: String?

        mutating func consumeLine(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix(":") else { return }
            guard trimmed.hasPrefix("data:") else { return }
            let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" {
                sawChunk = true
                return
            }
            guard let object = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else {
                if streamError == nil { streamError = "\(provider) returned invalid SSE JSON chunk" }
                return
            }
            if let error = HTTPTransport.errorDetail(in: object) {
                streamError = error
                return
            }
            sawChunk = true
            if let usageObj = object["usage"] as? [String: Any] { usage = usageObj }
            guard let choices = object["choices"] as? [[String: Any]], let first = choices.first,
                let delta = first["delta"] as? [String: Any]
            else { return }
            if let piece = delta["content"] as? String { content += piece }
            if let deltaCalls = delta["tool_calls"] as? [[String: Any]] {
                for call in deltaCalls {
                    let index = call["index"] as? Int ?? toolCallsByIndex.count
                    var partial = toolCallsByIndex[index] ?? PartialToolCall()
                    if let id = call["id"] as? String { partial.id += id }
                    if let fn = call["function"] as? [String: Any] {
                        if let name = fn["name"] as? String { partial.name += name }
                        if let args = fn["arguments"] as? String { partial.arguments += args }
                    }
                    toolCallsByIndex[index] = partial
                }
            }
        }
    }

    private static func streamOpenAISSE(
        session: URLSession, configuration: URLSessionConfiguration, request: URLRequest, provider: String, host: String,
        endpoint: String
    ) async throws -> JSONObjectBox {
        var accumulator = OpenAISSEAccumulator(provider: provider)
        var rawLines: [String] = []
        var isSSE = false

        let statusCode: Int
        let retryAfter: TimeInterval?
        #if !canImport(FoundationNetworking)
            _ = configuration
            let bytes: URLSession.AsyncBytes
            let response: URLResponse
            do { (bytes, response) = try await session.bytes(for: request) } catch {
                if ExecutionContext.isCancellationRequested || Task.isCancelled {
                    throw AgentError.message("\(provider) request cancelled")
                }
                throw AgentError.message("Cannot reach \(provider) at \(host): \(error.localizedDescription)")
            }
            guard let http = response as? HTTPURLResponse else {
                throw AgentError.message("\(provider) returned an invalid response")
            }
            statusCode = http.statusCode
            retryAfter = retryAfterDelay(from: http)
            isSSE = (http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? "").contains("text/event-stream")
            var totalBytes = 0
            do {
                for try await line in bytes.lines {
                    totalBytes += line.utf8.count
                    if totalBytes > 8_388_608 {
                        accumulator.streamError = "\(provider) returned an oversized stream buffer"
                        break
                    }
                    if !isSSE && rawLines.isEmpty && !accumulator.sawChunk {
                        if line.hasPrefix("data:") || line.hasPrefix(": ") || line.hasPrefix("event:") { isSSE = true }
                    }
                    if isSSE { accumulator.consumeLine(line) } else { rawLines.append(line) }
                }
            } catch {
                if ExecutionContext.isCancellationRequested || Task.isCancelled {
                    throw AgentError.message("\(provider) request cancelled")
                }
                throw AgentError.message("Cannot reach \(provider) at \(host): \(error.localizedDescription)")
            }
        #else
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await fetchData(session: session, request: request, configuration: configuration)
            } catch {
                if ExecutionContext.isCancellationRequested || Task.isCancelled {
                    throw AgentError.message("\(provider) request cancelled")
                }
                throw AgentError.message("Cannot reach \(provider) at \(host): \(error.localizedDescription)")
            }
            guard let http = response as? HTTPURLResponse else {
                throw AgentError.message("\(provider) returned an invalid response")
            }
            statusCode = http.statusCode
            retryAfter = retryAfterDelay(from: http)
            isSSE = (http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? "").contains("text/event-stream")
            let text = String(decoding: data, as: UTF8.self)
            if !isSSE && (text.hasPrefix("data:") || text.hasPrefix(": ") || text.hasPrefix("event:")) { isSSE = true }
            if data.count > 8_388_608 {
                accumulator.streamError = "\(provider) returned an oversized stream buffer"
            } else if isSSE {
                for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                    accumulator.consumeLine(String(line))
                }
            } else {
                rawLines = [text]
            }
        #endif

        let rawNonSSE = Data(rawLines.joined(separator: "\n").utf8)
        if retryableStatusCodes.contains(statusCode) {
            let detail =
                accumulator.streamError ?? ((try? JSONSerialization.jsonObject(with: rawNonSSE)) as? [String: Any]).flatMap(
                    errorDetail(in:)) ?? "transient HTTP error"
            throw RetryableError(message: "\(provider) HTTP \(statusCode): \(detail)", retryAfter: retryAfter)
        }
        if !isSSE {
            guard let object = (try? JSONSerialization.jsonObject(with: rawNonSSE)) as? [String: Any] else {
                throw AgentError.message("\(provider) returned invalid JSON at \(endpoint); verify the server base URL")
            }
            let apiError = errorDetail(in: object)
            guard (200..<300).contains(statusCode), apiError == nil else {
                throw AgentError.message("\(provider) HTTP \(statusCode): \(apiError ?? "request failed")")
            }
            return JSONObjectBox(value: object)
        }
        if let streamError = accumulator.streamError {
            throw AgentError.message("\(provider) HTTP \(statusCode): \(streamError)")
        }
        guard (200..<300).contains(statusCode) else {
            throw AgentError.message("\(provider) HTTP \(statusCode): request failed")
        }
        guard accumulator.sawChunk else {
            throw AgentError.message("\(provider) returned an incomplete or invalid SSE stream at \(endpoint)")
        }
        var message: [String: Any] = ["role": "assistant", "content": accumulator.content]
        if !accumulator.toolCallsByIndex.isEmpty {
            let ordered = accumulator.toolCallsByIndex.keys.sorted().map { idx -> [String: Any] in
                let call = accumulator.toolCallsByIndex[idx]!
                return [
                    "id": call.id.isEmpty ? "call_\(idx)" : call.id, "type": "function",
                    "function": ["name": call.name, "arguments": call.arguments],
                ]
            }
            message["tool_calls"] = ordered
        }
        var result: [String: Any] = ["choices": [["message": message]]]
        if let usage = accumulator.usage { result["usage"] = usage }
        return JSONObjectBox(value: result)
    }
}
