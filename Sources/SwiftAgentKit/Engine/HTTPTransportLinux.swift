#if canImport(FoundationNetworking)
    import Foundation
    import FoundationNetworking
    import Synchronization

    extension HTTPTransport {
        static func fetchDataLinux(
            request: URLRequest, configuration: URLSessionConfiguration, maxBytes: Int
        ) async throws -> (Data, URLResponse) {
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

        static func streamLinesLinux(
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
    }
#endif
