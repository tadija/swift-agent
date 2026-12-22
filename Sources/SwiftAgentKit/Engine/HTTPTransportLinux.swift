#if canImport(FoundationNetworking)
    import Foundation
    import FoundationNetworking
    import Synchronization

    extension HTTPTransport {
        static func streamLinesLinux(
            pooledSession: PooledSession, request: URLRequest, maxBytes: Int = 8_388_608,
            onResponse: @escaping @Sendable (HTTPURLResponse) -> Void, onLine: @escaping @Sendable (String) -> Void
        ) async throws -> (HTTPURLResponse, Bool) {
            struct State {
                var buffer: StreamLineBuffer
                var response: HTTPURLResponse?
                var cancelled = false
                var continuation: CheckedContinuation<(HTTPURLResponse, Bool), Error>?
                var task: URLSessionDataTask?
            }

            let state = Mutex(State(buffer: StreamLineBuffer(maxBytes: maxBytes)))
            @Sendable func resumeOnce(_ result: Result<(HTTPURLResponse, Bool), Error>) {
                let cont: CheckedContinuation<(HTTPURLResponse, Bool), Error>? = state.withLock { s in
                    let c = s.continuation
                    s.continuation = nil
                    return c
                }
                cont?.resume(with: result)
            }

            let handlers = SessionDelegateRouter.TaskHandlers(
                onResponse: { response in
                    if let http = response as? HTTPURLResponse {
                        state.withLock { $0.response = http }
                        onResponse(http)
                    }
                },
                onData: { data in
                    let (lines, oversized): ([String], Bool) = state.withLock { s in
                        let lines = s.buffer.append(data)
                        return (lines, s.buffer.exceededLimit)
                    }
                    for line in lines { onLine(line) }
                    return !oversized
                },
                onComplete: { error in
                    let (trailing, oversized, resp): (String?, Bool, HTTPURLResponse?) = state.withLock { s in
                        let trailing = s.buffer.finish()
                        let result = (trailing, s.buffer.exceededLimit, s.response)
                        s.response = nil
                        s.task = nil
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
    }
#endif
