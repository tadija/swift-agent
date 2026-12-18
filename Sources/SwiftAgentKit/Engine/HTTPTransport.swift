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
    static let retryableStatusCodes: Set<Int> = [408, 429, 500, 502, 503, 504]
    private static let retryableURLErrorCodes: Set<Int> = Set(
        [
            URLError.Code.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed,
            .notConnectedToInternet, .internationalRoamingOff, .callIsActive, .dataNotAllowed, .cannotLoadFromNetwork,
        ].map(\.rawValue))
    private static let sharedEphemeralSession: URLSession = URLSession(configuration: .ephemeral)

    struct RetryableError: Error {
        let message: String
        let retryAfter: TimeInterval?
    }

    static func isRetryableTransportError(_ error: Error) -> Bool {
        if let urlError = error as? URLError { return retryableURLErrorCodes.contains(urlError.code.rawValue) }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain { return retryableURLErrorCodes.contains(nsError.code) }
        return false
    }

    static func makeSession(
        for configuration: URLSessionConfiguration?
    ) -> (session: URLSession, configuration: URLSessionConfiguration, shouldInvalidate: Bool) {
        if let configuration { return (URLSession(configuration: configuration), configuration, true) }
        return (sharedEphemeralSession, .ephemeral, false)
    }

    static func validateBaseURL(_ host: String, provider: String) throws -> URL {
        guard let base = URL(string: host), ["http", "https"].contains(base.scheme), base.host != nil else {
            throw AgentError.message("\(provider) host URL must be an HTTP(S) URL")
        }
        return base
    }

    static func retryAfterDelay(from response: HTTPURLResponse) -> TimeInterval? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
            let seconds = Double(raw), seconds.isFinite, seconds >= 0
        else { return nil }
        return min(seconds, 30)
    }

    private static func sleepWithCancellation(delay: TimeInterval, deadline: TimeInterval, provider: String) async throws {
        let target = min(ProcessInfo.processInfo.systemUptime + delay, deadline)
        while ProcessInfo.processInfo.systemUptime < target {
            if ExecutionContext.isCancellationRequested { throw AgentError.cancelled }
            let remaining = target - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { break }
            let slice = min(0.05, remaining)
            do { try await Task.sleep(nanoseconds: UInt64(slice * 1_000_000_000)) } catch { throw AgentError.cancelled }
        }
        if ExecutionContext.isCancellationRequested { throw AgentError.cancelled }
        if ProcessInfo.processInfo.systemUptime >= deadline { throw AgentError.timedOut }
    }

    static func withRetry<T: Sendable>(
        provider: String, timeout: TimeInterval, maxRetries: Int, baseDelay: TimeInterval,
        operation: @escaping @Sendable (_ remaining: TimeInterval) async throws -> T
    ) async throws -> T {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var attempt = 0
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw AgentError.timedOut }
            if ExecutionContext.isCancellationRequested { throw AgentError.cancelled }
            do {
                return try await withDeadlineAndCancellation(
                    provider: provider, remaining: remaining, operation: { try await operation(remaining) })
            } catch let retryable as RetryableError {
                guard attempt < maxRetries else { throw AgentError.message(retryable.message) }
                let rawBackoff = min(baseDelay * pow(2.0, Double(attempt)), 10.0)
                let backoff = retryable.retryAfter ?? (rawBackoff * Double.random(in: 0.75...1.25))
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
                if ExecutionContext.isCancellationRequested || Task.isCancelled { throw AgentError.cancelled }
                if ProcessInfo.processInfo.systemUptime >= deadline { throw AgentError.timedOut }
                throw error
            }
        } onCancel: {
            work.cancel()
            watchdog.cancel()
        }
    }

    static func errorDetail(in object: [String: JSONValue]) -> String? {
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

    static func resolveEndpointURL(base: URL, endpoint: String) throws -> URL {
        let parts = endpoint.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let pathPart = String(parts[0])
        let withPath = base.appendingPathComponent(pathPart)
        guard parts.count == 2, var components = URLComponents(url: withPath, resolvingAgainstBaseURL: false) else {
            return withPath
        }
        components.percentEncodedQuery = String(parts[1])
        return components.url ?? withPath
    }

    static func post(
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
            for (header, value) in headers { request.setValue(value, forHTTPHeaderField: header) }
            request.httpBody = encodedBody
            let resolved = makeSession(for: configuration)
            defer { if resolved.shouldInvalidate { resolved.session.invalidateAndCancel() } }
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await fetchData(
                    session: resolved.session, request: request, configuration: resolved.configuration)
            } catch {
                if ExecutionContext.isCancellationRequested || Task.isCancelled { throw AgentError.cancelled }
                if let agentError = error as? AgentError { throw agentError }
                let message = "Cannot reach \(provider) at \(host): \(error.localizedDescription)"
                if isRetryableTransportError(error) { throw RetryableError(message: message, retryAfter: nil) }
                throw AgentError.message(message)
            }
            return try decodeJSONPostResponse(data: data, response: response, provider: provider, endpoint: endpoint)
        }
    }

    private static func fetchData(
        session: URLSession, request: URLRequest, configuration: URLSessionConfiguration, maxBytes: Int = 4_194_304
    ) async throws -> (Data, URLResponse) {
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
    }

    /// Executes an HTTP request and invokes `onLine` incrementally on both macOS and Linux.
    static func executeLineStream(
        session: URLSession, configuration: URLSessionConfiguration, request: URLRequest, provider: String, host: String,
        maxBytes: Int = 8_388_608, onResponse: @escaping @Sendable (HTTPURLResponse) -> Void = { _ in },
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> (statusCode: Int, retryAfter: TimeInterval?, oversized: Bool) {
        #if !canImport(FoundationNetworking)
            _ = configuration
            let bytes: URLSession.AsyncBytes
            let response: URLResponse
            do { (bytes, response) = try await session.bytes(for: request) } catch {
                if ExecutionContext.isCancellationRequested || Task.isCancelled { throw AgentError.cancelled }
                let message = "Cannot reach \(provider) at \(host): \(error.localizedDescription)"
                if isRetryableTransportError(error) { throw RetryableError(message: message, retryAfter: nil) }
                throw AgentError.message(message)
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
                if ExecutionContext.isCancellationRequested || Task.isCancelled { throw AgentError.cancelled }
                let message = "Cannot reach \(provider) at \(host): \(error.localizedDescription)"
                if isRetryableTransportError(error) { throw RetryableError(message: message, retryAfter: nil) }
                throw AgentError.message(message)
            }
            return (http.statusCode, retryAfterDelay(from: http), oversized)
        #else
            _ = session
            let response: HTTPURLResponse
            let oversized: Bool
            do {
                (response, oversized) = try await streamLinesLinux(
                    request: request, configuration: configuration, maxBytes: maxBytes, onResponse: onResponse, onLine: onLine)
            } catch {
                if ExecutionContext.isCancellationRequested || Task.isCancelled { throw AgentError.cancelled }
                let message = "Cannot reach \(provider) at \(host): \(error.localizedDescription)"
                if isRetryableTransportError(error) { throw RetryableError(message: message, retryAfter: nil) }
                throw AgentError.message(message)
            }
            return (response.statusCode, retryAfterDelay(from: response), oversized)
        #endif
    }
}
