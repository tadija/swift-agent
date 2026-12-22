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
    private static let sharedPooledSession = PooledSession(configuration: .ephemeral, shouldInvalidate: false)

    final class SessionDelegateRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        struct TaskHandlers: Sendable {
            let onResponse: @Sendable (URLResponse) -> Void
            let onData: @Sendable (Data) -> Bool
            let onComplete: @Sendable (Error?) -> Void
        }

        private let handlersByTask = Mutex<[Int: TaskHandlers]>([:])

        func register(taskIdentifier: Int, handlers: TaskHandlers) { handlersByTask.withLock { $0[taskIdentifier] = handlers } }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            let onResponse = handlersByTask.withLock { $0[dataTask.taskIdentifier]?.onResponse }
            onResponse?(response)
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let onData = handlersByTask.withLock { $0[dataTask.taskIdentifier]?.onData }
            if let onData, !onData(data) { dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let onComplete = handlersByTask.withLock { $0.removeValue(forKey: task.taskIdentifier)?.onComplete }
            onComplete?(error)
        }
    }

    struct PooledSession: Sendable {
        let session: URLSession
        let router: SessionDelegateRouter
        let shouldInvalidate: Bool
        private let additionalHeaders: [(String, String)]

        init(configuration: URLSessionConfiguration, shouldInvalidate: Bool) {
            let router = SessionDelegateRouter()
            self.session = URLSession(configuration: configuration, delegate: router, delegateQueue: nil)
            self.router = router
            self.shouldInvalidate = shouldInvalidate
            if let headers = configuration.httpAdditionalHeaders {
                self.additionalHeaders = headers.compactMap { key, value in
                    guard let name = key as? String, let text = value as? String else { return nil }
                    return (name, text)
                }
            } else {
                self.additionalHeaders = []
            }
        }

        func prepareRequest(_ request: URLRequest) -> URLRequest {
            guard !additionalHeaders.isEmpty else { return request }
            var updated = request
            for (name, value) in additionalHeaders where updated.value(forHTTPHeaderField: name) == nil {
                updated.setValue(value, forHTTPHeaderField: name)
            }
            return updated
        }

        func invalidateIfNeeded() { if shouldInvalidate { session.invalidateAndCancel() } }
    }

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

    static func makeSession(for configuration: URLSessionConfiguration?) -> PooledSession {
        if let configuration { return PooledSession(configuration: configuration, shouldInvalidate: true) }
        return sharedPooledSession
    }

    private static let credentialHeaderNames: Set<String> = [
        "authorization", "proxy-authorization", "x-api-key", "x-goog-api-key", "api-key",
    ]

    static func isLoopbackHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.hasSuffix(".") { host = String(host.dropLast()) }
        if host == "localhost" || host == "::1" || host == "0:0:0:0:0:0:0:1" { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        if octets.count == 4, octets.allSatisfy({ UInt8($0) != nil }), octets[0] == "127" { return true }
        return false
    }

    static func hasCredentialHeader(_ headers: [String: String]) -> Bool {
        headers.contains { name, value in
            credentialHeaderNames.contains(name.lowercased()) && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    static func validateBaseURL(_ host: String, provider: String, headers: [String: String] = [:]) throws -> URL {
        guard let base = URL(string: host), let scheme = base.scheme?.lowercased(), ["http", "https"].contains(scheme),
            let hostname = base.host, !hostname.isEmpty
        else { throw AgentError.message("\(provider) host URL must be an HTTP(S) URL") }
        if scheme == "http" && !isLoopbackHost(hostname) && hasCredentialHeader(headers) {
            throw AgentError.message(
                "\(provider) refuses to send API keys over plaintext HTTP to non-loopback host '\(hostname)'; use https:// or a loopback URL"
            )
        }
        return base
    }

    static func validateAuthenticatedProvider(
        provider: String, baseURL: String, apiKeyEnv: String, headers: [String: String], apiKeyHeader: String,
        apiKeyPrefix: String = "", environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        var effectiveHeaders = headers
        let key = environment[apiKeyEnv]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasKey = key.map { !$0.isEmpty } ?? false
        if let key, !key.isEmpty { effectiveHeaders[apiKeyHeader] = apiKeyPrefix + key }
        let base = try validateBaseURL(baseURL, provider: provider, headers: effectiveHeaders)
        if !isLoopbackHost(base.host ?? "") && !hasKey {
            throw AgentError.message("Set \(apiKeyEnv) in the environment for \(provider) harness")
        }
    }

    private static let retryAfterMaxDelay: TimeInterval = 30
    private static let shortWeekdays: Set<String> = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
    private static let longWeekdays: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
    ]
    private static let monthNumbers: [String: Int] = [
        "jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6, "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11,
        "dec": 12,
    ]

    static func retryAfterDelay(from response: HTTPURLResponse, now: Date = Date()) -> TimeInterval? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
        return parseRetryAfter(raw, now: now)
    }

    static func parseRetryAfter(_ raw: String, now: Date = Date()) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let seconds = Double(trimmed), seconds.isFinite, seconds >= 0 { return min(seconds, retryAfterMaxDelay) }
        guard let date = parseHTTPDate(trimmed, referenceDate: now) else { return nil }
        let delta = date.timeIntervalSince(now)
        return min(max(0, delta), retryAfterMaxDelay)
    }

    static func parseHTTPDate(_ raw: String, referenceDate: Date = Date()) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        var calendar = Calendar(identifier: .gregorian)
        guard let gmt = TimeZone(secondsFromGMT: 0) else { return nil }
        calendar.timeZone = gmt

        func parseTime(_ value: String) -> (Int, Int, Int)? {
            let parts = value.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 3, parts.allSatisfy({ $0.count == 2 }), let hour = Int(parts[0]), let minute = Int(parts[1]),
                let second = Int(parts[2]), (0...23).contains(hour), (0...59).contains(minute), (0...60).contains(second)
            else { return nil }
            return (hour, minute, min(second, 59))
        }

        func makeDate(year: Int, month: Int, day: Int, time: (Int, Int, Int)) -> Date? {
            guard (1...9999).contains(year), (1...12).contains(month), (1...31).contains(day) else { return nil }
            var components = DateComponents()
            components.calendar = calendar
            components.timeZone = gmt
            components.year = year
            components.month = month
            components.day = day
            components.hour = time.0
            components.minute = time.1
            components.second = time.2
            guard let date = calendar.date(from: components) else { return nil }
            let roundTrip = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            guard roundTrip.year == year, roundTrip.month == month, roundTrip.day == day, roundTrip.hour == time.0,
                roundTrip.minute == time.1, roundTrip.second == time.2
            else { return nil }
            return date
        }

        switch tokens.count {
        case 6:
            // IMF-fixdate (RFC 7231 / RFC 1123): "Sun, 06 Nov 1994 08:49:37 GMT"
            guard tokens[0].hasSuffix(","), shortWeekdays.contains(tokens[0].dropLast().lowercased()),
                (1...2).contains(tokens[1].count), let day = Int(tokens[1]), let month = monthNumbers[tokens[2].lowercased()],
                tokens[3].count == 4, let year = Int(tokens[3]), let time = parseTime(tokens[4]),
                ["gmt", "utc"].contains(tokens[5].lowercased())
            else { return nil }
            return makeDate(year: year, month: month, day: day, time: time)

        case 4:
            // Obsolete RFC 850: "Sunday, 06-Nov-94 08:49:37 GMT"
            guard tokens[0].hasSuffix(","), longWeekdays.contains(tokens[0].dropLast().lowercased()),
                let time = parseTime(tokens[2]), ["gmt", "utc"].contains(tokens[3].lowercased())
            else { return nil }
            let dateParts = tokens[1].split(separator: "-", omittingEmptySubsequences: false)
            guard dateParts.count == 3, (1...2).contains(dateParts[0].count), let day = Int(dateParts[0]),
                let month = monthNumbers[dateParts[1].lowercased()], dateParts[2].count == 2, let shortYear = Int(dateParts[2])
            else { return nil }
            let currentYear = calendar.component(.year, from: referenceDate)
            var year = (currentYear / 100) * 100 + shortYear
            if year > currentYear + 50 { year -= 100 } else if year < currentYear - 50 { year += 100 }
            return makeDate(year: year, month: month, day: day, time: time)

        case 5:
            // ANSI C asctime(): "Sun Nov  6 08:49:37 1994"
            guard shortWeekdays.contains(tokens[0].lowercased()), let month = monthNumbers[tokens[1].lowercased()],
                (1...2).contains(tokens[2].count), let day = Int(tokens[2]), let time = parseTime(tokens[3]),
                tokens[4].count == 4, let year = Int(tokens[4])
            else { return nil }
            return makeDate(year: year, month: month, day: day, time: time)

        default: return nil
        }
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
        let base = try validateBaseURL(host, provider: provider, headers: headers)
        let encodedBody = try JSONValue.encodeObject(body)
        let url = try resolveEndpointURL(base: base, endpoint: endpoint)
        let resolved = makeSession(for: configuration)
        defer { resolved.invalidateIfNeeded() }
        return try await withRetry(provider: provider, timeout: timeout, maxRetries: maxRetries, baseDelay: baseDelay) {
            remaining in
            var request = URLRequest(url: url, timeoutInterval: remaining)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (header, value) in headers { request.setValue(value, forHTTPHeaderField: header) }
            request.httpBody = encodedBody
            let (data, response): (Data, URLResponse)
            do { (data, response) = try await fetchData(pooledSession: resolved, request: request) } catch {
                if ExecutionContext.isCancellationRequested || Task.isCancelled { throw AgentError.cancelled }
                if let agentError = error as? AgentError { throw agentError }
                let message = "Cannot reach \(provider) at \(host): \(error.localizedDescription)"
                if isRetryableTransportError(error) { throw RetryableError(message: message, retryAfter: nil) }
                throw AgentError.message(message)
            }
            return try decodeJSONPostResponse(data: data, response: response, provider: provider, endpoint: endpoint)
        }
    }

    static func fetchData(
        pooledSession: PooledSession, request: URLRequest, maxBytes: Int = 4_194_304
    ) async throws -> (Data, URLResponse) {
        struct State {
            var response: URLResponse?
            var buffer = Data()
            var oversized = false
            var cancelled = false
            var continuation: CheckedContinuation<(Data, URLResponse), Error>?
            var task: URLSessionDataTask?
        }

        let state = Mutex(State())
        @Sendable func resumeOnce(_ result: Result<(Data, URLResponse), Error>) {
            let cont: CheckedContinuation<(Data, URLResponse), Error>? = state.withLock { s in
                let c = s.continuation
                s.continuation = nil
                return c
            }
            cont?.resume(with: result)
        }

        let handlers = SessionDelegateRouter.TaskHandlers(
            onResponse: { response in state.withLock { $0.response = response } },
            onData: { data in
                state.withLock { s in
                    if s.buffer.count + data.count > maxBytes {
                        s.oversized = true
                        return false
                    }
                    s.buffer.append(data)
                    return true
                }
            },
            onComplete: { error in
                let (resp, data, wasOversized): (URLResponse?, Data, Bool) = state.withLock { s in
                    let snapshot = (s.response, s.buffer, s.oversized)
                    s.response = nil
                    s.buffer = Data()
                    s.task = nil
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
            })

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let started: Bool = state.withLock { s in
                    if s.cancelled { return false }
                    s.continuation = continuation
                    let task = pooledSession.session.dataTask(with: pooledSession.prepareRequest(request))
                    s.task = task
                    pooledSession.router.register(taskIdentifier: task.taskIdentifier, handlers: handlers)
                    task.resume()
                    return true
                }
                if !started { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let task: URLSessionDataTask? = state.withLock { s in
                s.cancelled = true
                return s.task
            }
            task?.cancel()
        }
    }

    /// Executes an HTTP request and invokes `onLine` incrementally on both macOS and Linux.
    static func executeLineStream(
        pooledSession: PooledSession, request: URLRequest, provider: String, host: String, maxBytes: Int = 8_388_608,
        onResponse: @escaping @Sendable (HTTPURLResponse) -> Void = { _ in }, onLine: @escaping @Sendable (String) -> Void
    ) async throws -> (statusCode: Int, retryAfter: TimeInterval?, oversized: Bool) {
        #if !canImport(FoundationNetworking)
            let bytes: URLSession.AsyncBytes
            let response: URLResponse
            do { (bytes, response) = try await pooledSession.session.bytes(for: pooledSession.prepareRequest(request)) } catch {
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
            let response: HTTPURLResponse
            let oversized: Bool
            do {
                (response, oversized) = try await streamLinesLinux(
                    pooledSession: pooledSession, request: request, maxBytes: maxBytes, onResponse: onResponse, onLine: onLine)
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
