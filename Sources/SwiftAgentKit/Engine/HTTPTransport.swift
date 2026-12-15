import Foundation
import Synchronization
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Incremental newline splitter over arbitrary byte chunks with a total-byte cap.
struct StreamLineBuffer: Sendable {
    let maxBytes: Int
    private var pending = Data()
    private(set) var totalBytes = 0
    private(set) var exceededLimit = false

    init(maxBytes: Int = 8_388_608) { self.maxBytes = maxBytes }

    mutating func append(_ chunk: Data) -> [String] {
        guard !exceededLimit else { return [] }
        totalBytes += chunk.count
        if totalBytes > maxBytes {
            exceededLimit = true
            pending.removeAll(keepingCapacity: false)
            return []
        }
        pending.append(chunk)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            var lineData = pending[pending.startIndex..<newline]
            if lineData.last == 0x0D { lineData = lineData.dropLast() }
            lines.append(String(decoding: lineData, as: UTF8.self))
            pending.removeSubrange(pending.startIndex...newline)
        }
        return lines
    }

    mutating func finish() -> String? {
        guard !exceededLimit, !pending.isEmpty else { return nil }
        var lineData = pending[...]
        if lineData.last == 0x0D { lineData = lineData.dropLast() }
        pending.removeAll(keepingCapacity: false)
        return String(decoding: lineData, as: UTF8.self)
    }
}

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
        let notifier = ExecutionContext.cancellationNotifier
        let cancelToken = notifier?.onCancel { work.cancel() }
        defer { notifier?.remove(cancelToken) }
        let needsPolling = notifier == nil || ExecutionContext.stopFile != nil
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
                let slice = needsPolling ? min(0.05, left) : left
                try? await Task.sleep(nanoseconds: UInt64(slice * 1_000_000_000))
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

    private static func errorDetail(in object: [String: JSONValue]) -> String? {
        guard let error = object["error"], !error.isNull else { return nil }
        if let message = error["message"]?.stringValue { return message }
        return error.descriptionText
    }

    private static func decodeJSONPostResponse(
        data: Data, response: URLResponse, provider: String, endpoint: String
    ) throws -> [String: JSONValue] {
        guard data.count <= 4_194_304, let http = response as? HTTPURLResponse else {
            throw AgentError.message("\(provider) returned an invalid or oversized response")
        }
        if retryableStatusCodes.contains(http.statusCode) {
            let detail = (try? JSONValue.decodeObject(from: data)).flatMap(errorDetail(in:)) ?? "transient HTTP error"
            throw RetryableError(
                message: "\(provider) HTTP \(http.statusCode): \(detail)", retryAfter: retryAfterDelay(from: http))
        }
        guard let object = try? JSONValue.decodeObject(from: data) else {
            throw AgentError.message("\(provider) returned invalid JSON at \(endpoint); verify the server base URL")
        }
        let apiError = errorDetail(in: object)
        guard (200..<300).contains(http.statusCode), apiError == nil else {
            throw AgentError.message("\(provider) HTTP \(http.statusCode): \(apiError ?? "request failed")")
        }
        return object
    }

    static func post(
        provider: String, host: String, endpoint: String, body: [String: JSONValue], timeout: TimeInterval,
        configuration: URLSessionConfiguration = .ephemeral, headers: [String: String] = [:], maxRetries: Int = 3,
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
                struct State {
                    var response: URLResponse?
                    var buffer = Data()
                    var oversized = false
                    var cancelled = false
                    var continuation: CheckedContinuation<(Data, URLResponse), Error>?
                    var task: URLSessionDataTask?
                }

                let maxBytes: Int
                let state = Mutex(State())
                init(maxBytes: Int) { self.maxBytes = maxBytes }

                func resumeOnce(_ result: Result<(Data, URLResponse), Error>) {
                    let cont: CheckedContinuation<(Data, URLResponse), Error>? = state.withLock { s in
                        let c = s.continuation
                        s.continuation = nil
                        return c
                    }
                    cont?.resume(with: result)
                }

                func urlSession(
                    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
                ) {
                    state.withLock { $0.response = response }
                    completionHandler(.allow)
                }

                func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
                    let exceeds: Bool = state.withLock { s in
                        let over = s.buffer.count + data.count > maxBytes
                        if over { s.oversized = true } else { s.buffer.append(data) }
                        return over
                    }
                    if exceeds { dataTask.cancel() }
                }

                func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                    let (resp, data, wasOversized): (URLResponse?, Data, Bool) = state.withLock { s in
                        let snapshot = (s.response, s.buffer, s.oversized)
                        s.response = nil
                        s.buffer = Data()
                        return snapshot
                    }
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
                    let started: Bool = delegate.state.withLock { s in
                        if s.cancelled { return false }
                        s.continuation = continuation
                        let task = delegateSession.dataTask(with: request)
                        s.task = task
                        task.resume()
                        return true
                    }
                    if !started { continuation.resume(throwing: CancellationError()) }
                }
            } onCancel: {
                delegate.state.withLock { s in
                    s.cancelled = true
                    s.task?.cancel()
                }
            }
        #endif
    }

    #if canImport(FoundationNetworking)
        private static func streamLines(
            request: URLRequest, configuration: URLSessionConfiguration, maxBytes: Int = 8_388_608,
            onResponse: @escaping @Sendable (HTTPURLResponse) -> Void, onLine: @escaping @Sendable (String) -> Void
        ) async throws -> (HTTPURLResponse, Bool) {
            final class StreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
                struct State {
                    var buffer: StreamLineBuffer
                    var response: HTTPURLResponse?
                    var cancelled = false
                    var continuation: CheckedContinuation<(HTTPURLResponse, Bool), Error>?
                    var task: URLSessionDataTask?
                }

                let state: Mutex<State>
                let onResponse: @Sendable (HTTPURLResponse) -> Void
                let onLine: @Sendable (String) -> Void

                init(
                    maxBytes: Int, onResponse: @escaping @Sendable (HTTPURLResponse) -> Void,
                    onLine: @escaping @Sendable (String) -> Void
                ) {
                    self.state = Mutex(State(buffer: StreamLineBuffer(maxBytes: maxBytes)))
                    self.onResponse = onResponse
                    self.onLine = onLine
                }

                func resumeOnce(_ result: Result<(HTTPURLResponse, Bool), Error>) {
                    let cont: CheckedContinuation<(HTTPURLResponse, Bool), Error>? = state.withLock { s in
                        let c = s.continuation
                        s.continuation = nil
                        return c
                    }
                    cont?.resume(with: result)
                }

                func urlSession(
                    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
                ) {
                    if let http = response as? HTTPURLResponse {
                        state.withLock { $0.response = http }
                        onResponse(http)
                    }
                    completionHandler(.allow)
                }

                func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
                    let (lines, oversized): ([String], Bool) = state.withLock { s in
                        let lines = s.buffer.append(data)
                        return (lines, s.buffer.exceededLimit)
                    }
                    for line in lines { onLine(line) }
                    if oversized { dataTask.cancel() }
                }

                func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                    let (trailing, oversized, resp): (String?, Bool, HTTPURLResponse?) = state.withLock { s in
                        let trailing = s.buffer.finish()
                        let result = (trailing, s.buffer.exceededLimit, s.response)
                        s.response = nil
                        return result
                    }
                    if let trailing { onLine(trailing) }
                    if oversized, let resp {
                        resumeOnce(.success((resp, true)))
                    } else if let error {
                        resumeOnce(.failure(error))
                    } else if let resp {
                        resumeOnce(.success((resp, false)))
                    } else {
                        resumeOnce(.failure(AgentError.message("Invalid HTTP response")))
                    }
                }
            }

            let delegate = StreamDelegate(maxBytes: maxBytes, onResponse: onResponse, onLine: onLine)
            let delegateSession = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            defer { delegateSession.invalidateAndCancel() }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let started: Bool = delegate.state.withLock { s in
                        if s.cancelled { return false }
                        s.continuation = continuation
                        let task = delegateSession.dataTask(with: request)
                        s.task = task
                        task.resume()
                        return true
                    }
                    if !started { continuation.resume(throwing: CancellationError()) }
                }
            } onCancel: {
                delegate.state.withLock { s in
                    s.cancelled = true
                    s.task?.cancel()
                }
            }
        }
    #endif

    /// Executes an HTTP request and invokes `onLine` incrementally on both macOS and Linux.
    private static func executeLineStream(
        session: URLSession, configuration: URLSessionConfiguration, request: URLRequest, provider: String, host: String,
        maxBytes: Int = 8_388_608, onResponse: @escaping @Sendable (HTTPURLResponse) -> Void = { _ in },
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> (statusCode: Int, retryAfter: TimeInterval?, oversized: Bool) {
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
            onResponse(http)
            var totalBytes = 0
            var oversized = false
            do {
                for try await line in bytes.lines {
                    totalBytes += line.utf8.count
                    if totalBytes > maxBytes {
                        oversized = true
                        break
                    }
                    onLine(line)
                }
            } catch {
                if ExecutionContext.isCancellationRequested || Task.isCancelled {
                    throw AgentError.message("\(provider) request cancelled")
                }
                throw AgentError.message("Cannot reach \(provider) at \(host): \(error.localizedDescription)")
            }
            return (http.statusCode, retryAfterDelay(from: http), oversized)
        #else
            _ = session
            let response: HTTPURLResponse
            let oversized: Bool
            do {
                (response, oversized) = try await streamLines(
                    request: request, configuration: configuration, maxBytes: maxBytes, onResponse: onResponse, onLine: onLine)
            } catch {
                if ExecutionContext.isCancellationRequested || Task.isCancelled {
                    throw AgentError.message("\(provider) request cancelled")
                }
                throw AgentError.message("Cannot reach \(provider) at \(host): \(error.localizedDescription)")
            }
            return (response.statusCode, retryAfterDelay(from: response), oversized)
        #endif
    }

    static func postNDJSONStream(
        provider: String, host: String, endpoint: String, body: [String: JSONValue], timeout: TimeInterval,
        configuration: URLSessionConfiguration = .ephemeral, headers: [String: String] = [:], maxRetries: Int = 3,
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
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            return try await streamNDJSON(
                session: session, configuration: configuration, request: request, provider: provider, host: host,
                endpoint: endpoint)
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
        configuration: URLSessionConfiguration = .ephemeral, headers: [String: String] = [:], maxRetries: Int = 3,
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
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            return try await streamOpenAISSE(
                session: session, configuration: configuration, request: request, provider: provider, host: host,
                endpoint: endpoint)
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
        configuration: URLSessionConfiguration = .ephemeral, headers: [String: String] = [:], maxRetries: Int = 3,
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
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            return try await streamAnthropicSSE(
                session: session, configuration: configuration, request: request, provider: provider, host: host,
                endpoint: endpoint)
        }
    }

    private struct AnthropicSSEAccumulator: Sendable {
        enum PartialBlock: Sendable {
            case text(String)
            case toolUse(id: String, name: String, inputJSON: String, initialInput: [String: JSONValue]?)
        }

        let provider: String
        var blocks: [Int: PartialBlock] = [:]
        var inputTokens: Int?
        var outputTokens: Int?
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
                }
            case "content_block_start":
                let index = object["index"]?.intValue ?? blocks.count
                if let block = object["content_block"]?.objectValue {
                    switch block["type"]?.stringValue {
                    case "text":
                        let initial = block["text"]?.stringValue ?? ""
                        blocks[index] = .text(initial)
                        if !initial.isEmpty { return initial }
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
        if !usage.isEmpty { result["usage"] = .object(usage) }
        return result
    }
}
