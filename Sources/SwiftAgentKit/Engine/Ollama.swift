import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// An in-process agent: Ollama supplies tool calls; engine executes worktree tools.
struct OllamaAdapter: HarnessAdapter {
    let name = "ollama"
    let configuration: Configuration
    var request: (String, [String: Any], TimeInterval) throws -> [String: Any]

    init(configuration: Configuration) {
        self.configuration = configuration
        self.request = { endpoint, body, timeout in
            if endpoint == "api/chat" {
                var streamingBody = body
                streamingBody["stream"] = true
                return try OllamaHTTP.postStream(
                    host: configuration.harness.ollama.host, endpoint: endpoint, body: streamingBody, timeout: timeout)
            }
            return try OllamaHTTP.post(
                host: configuration.harness.ollama.host, endpoint: endpoint, body: body, timeout: timeout)
        }
    }

    func detect(in directory: URL) throws {
        guard let model = configuration.harness.ollama.model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw AgentError.message(
                "Set harness.ollama.model in configuration or pass --ollama-model NAME (use an installed tool-capable model)")
        }
        let info = try request("api/show", ["model": model], 10)
        guard (info["capabilities"] as? [String])?.contains("tools") == true else {
            throw AgentError.message(
                "Ollama model \(model) does not advertise tool support; choose a tool-capable model and update Ollama if needed"
            )
        }
    }

    static func compactMessages(_ messages: [[String: Any]], contextLength: Int) -> [[String: Any]] {
        let characterBudget = max(4096, contextLength * 3)
        func messageLength(_ message: [String: Any]) -> Int { (message["content"] as? String)?.count ?? 0 }
        var total = messages.reduce(0) { $0 + messageLength($1) }
        guard total > characterBudget, messages.count > 8 else { return messages }
        var result = messages
        let protectedTailStart = result.count - 6
        for index in 2..<protectedTailStart where total > characterBudget {
            guard result[index]["role"] as? String == "tool", let content = result[index]["content"] as? String,
                content.count > 256
            else { continue }
            let compacted = String(content.prefix(200)) + "\n[earlier tool output compacted]"
            total -= content.count - compacted.count
            result[index]["content"] = compacted
        }
        return result
    }

    func run(prompt: String, cwd: URL, timeout: TimeInterval) throws -> CommandResult {
        guard let model = configuration.harness.ollama.model else {
            throw AgentError.message("Set harness.ollama.model or --ollama-model NAME")
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let tools = OllamaTools(
            root: cwd, protectedPaths: configuration.protectedPaths, deadline: deadline, mode: configuration.mode)
        var messages: [[String: Any]] = [
            [
                "role": "system",
                "content":
                    "You are a workspace agent in a tool-calling loop. Follow the supplied execution contract and mission. Use the supplied tools to inspect and edit the workspace. Tool errors are recoverable: correct the arguments and retry. Finish with a concise explanation after completing your work. Use run_command for Git inspection, builds, and tests. The orchestrator also runs baseline and final verification independently.",
            ], ["role": "user", "content": prompt],
        ]
        do {
            for _ in 0..<configuration.harness.ollama.maxTurns {
                try tools.checkBudget()
                let payloadMessages = Self.compactMessages(messages, contextLength: configuration.harness.ollama.contextLength)
                let response = try request(
                    "api/chat",
                    [
                        "model": model, "messages": payloadMessages, "tools": tools.schemas, "stream": false,
                        "options": ["num_ctx": configuration.harness.ollama.contextLength],
                    ], max(0.001, deadline - ProcessInfo.processInfo.systemUptime))
                try tools.checkBudget()
                guard response["done"] as? Bool == true, let message = response["message"] as? [String: Any],
                    message["role"] as? String == "assistant"
                else { throw AgentError.message("Ollama returned an incomplete or invalid chat response") }
                messages.append(message)  // Preserve thinking and tool calls for subsequent turns.
                if let rawCalls = message["tool_calls"], !(rawCalls is [[String: Any]]) {
                    throw AgentError.message("Ollama returned invalid tool calls")
                }
                let calls = message["tool_calls"] as? [[String: Any]] ?? []
                if calls.isEmpty {
                    guard let content = message["content"] as? String,
                        !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else { throw AgentError.message("Ollama returned neither tool calls nor a final response") }
                    return CommandResult(status: 0, output: content, timedOut: false)
                }
                guard calls.count <= 16 else { throw AgentError.message("Ollama requested more than 16 tools in one turn") }
                for call in calls {
                    try tools.checkBudget()
                    guard let function = call["function"] as? [String: Any], let name = function["name"] as? String,
                        let arguments = function["arguments"] as? [String: Any]
                    else { throw AgentError.message("Ollama returned a malformed tool call") }
                    let output: String
                    do { output = try tools.execute(name, arguments: arguments) } catch {
                        try tools.checkBudget()
                        output = "Tool error: \(error)"
                    }
                    messages.append(["role": "tool", "tool_name": name, "content": OllamaTools.bounded(output)])
                }
            }
            return CommandResult(
                status: 1,
                output: "Ollama exceeded harness.ollama.maxTurns (\(configuration.harness.ollama.maxTurns)) without finishing",
                timedOut: false)
        } catch {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                return CommandResult(status: 1, output: "Ollama iteration timed out", timedOut: true)
            }
            throw error
        }
    }
}

enum OllamaHTTP {
    /// Accessed only before signal()/after wait() on the semaphore.
    private final class Reply: @unchecked Sendable {
        var data: Data?
        var response: URLResponse?
        var error: Error?
    }

    static func post(
        host: String, endpoint: String, body: [String: Any], timeout: TimeInterval,
        configuration: URLSessionConfiguration = .ephemeral, headers: [String: String] = [:]
    ) throws -> [String: Any] {
        guard let base = URL(string: host), ["http", "https"].contains(base.scheme), base.host != nil else {
            throw AgentError.message("harness.ollama.host must be an HTTP(S) URL")
        }
        var request = URLRequest(url: base.appendingPathComponent(endpoint), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (header, value) in headers { request.setValue(value, forHTTPHeaderField: header) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let reply = Reply()
        let ready = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, response, error in
            reply.data = data
            reply.response = response
            reply.error = error
            ready.signal()
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        task.resume()
        while ready.wait(timeout: .now() + 0.05) == .timedOut {
            if ExecutionContext.isCancellationRequested {
                task.cancel();
                throw AgentError.message("Ollama request cancelled")
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                task.cancel();
                throw AgentError.message("Ollama request timed out")
            }
        }
        if let error = reply.error { throw AgentError.message("Cannot reach Ollama at \(host): \(error.localizedDescription)") }
        guard let data = reply.data, data.count <= 4_194_304, let response = reply.response as? HTTPURLResponse else {
            throw AgentError.message("Ollama returned an invalid or oversized response")
        }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw AgentError.message(
                "Ollama returned invalid JSON at \(endpoint); set harness.ollama.host to the server base URL (for example http://192.168.1.50:11434)"
            )
        }
        guard (200..<300).contains(response.statusCode), object["error"] == nil else {
            throw AgentError.message(
                "Ollama HTTP \(response.statusCode): \(String(describing: object["error"] ?? "request failed"))")
        }
        return object
    }

    private final class StreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let ready = DispatchSemaphore(value: 0)
        private var buffer = Data()
        private var statusCode: Int?
        private var completionError: Error?
        private var content = ""
        private var thinking = ""
        private var toolCalls: [[String: Any]] = []
        private var done = false
        private var streamError: String?

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            lock.withLock { statusCode = (response as? HTTPURLResponse)?.statusCode }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.withLock {
                buffer.append(data)
                if buffer.count > 8_388_608 && streamError == nil {
                    streamError = "Ollama returned an oversized stream buffer"
                    buffer.removeAll()
                    return
                }
                while let newline = buffer.firstIndex(of: 0x0a) {
                    let line = buffer.prefix(upTo: newline)
                    buffer.removeSubrange(...newline)
                    consumeLine(Data(line))
                }
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.withLock {
                if !buffer.isEmpty {
                    consumeLine(buffer)
                    buffer.removeAll()
                }
                completionError = error
            }
            ready.signal()
        }

        private func consumeLine(_ line: Data) {
            let trimmed = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            guard let object = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] else {
                if streamError == nil { streamError = "Ollama returned invalid NDJSON at stream chunk" }
                return
            }
            if let error = object["error"] {
                streamError = String(describing: error)
                return
            }
            if let message = object["message"] as? [String: Any] {
                if let piece = message["content"] as? String { content += piece }
                if let think = message["thinking"] as? String { thinking += think }
                if let calls = message["tool_calls"] as? [[String: Any]] { toolCalls.append(contentsOf: calls) }
            }
            if object["done"] as? Bool == true { done = true }
        }

        func wait(host: String, endpoint: String, task: URLSessionDataTask, timeout: TimeInterval) throws -> [String: Any] {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while ready.wait(timeout: .now() + 0.05) == .timedOut {
                if ExecutionContext.isCancellationRequested {
                    task.cancel()
                    throw AgentError.message("Ollama request cancelled")
                }
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    task.cancel()
                    throw AgentError.message("Ollama request timed out")
                }
            }
            return try lock.withLock {
                if let completionError {
                    throw AgentError.message("Cannot reach Ollama at \(host): \(completionError.localizedDescription)")
                }
                guard let statusCode else { throw AgentError.message("Ollama returned an invalid response") }
                if let streamError { throw AgentError.message("Ollama HTTP \(statusCode): \(streamError)") }
                guard (200..<300).contains(statusCode) else {
                    throw AgentError.message("Ollama HTTP \(statusCode): request failed")
                }
                guard done else { throw AgentError.message("Ollama returned an incomplete or invalid stream at \(endpoint)") }
                var message: [String: Any] = ["role": "assistant", "content": content]
                if !thinking.isEmpty { message["thinking"] = thinking }
                if !toolCalls.isEmpty { message["tool_calls"] = toolCalls }
                return ["done": true, "message": message]
            }
        }
    }

    static func postStream(
        host: String, endpoint: String, body: [String: Any], timeout: TimeInterval,
        configuration: URLSessionConfiguration = .ephemeral
    ) throws -> [String: Any] {
        guard let base = URL(string: host), ["http", "https"].contains(base.scheme), base.host != nil else {
            throw AgentError.message("harness.ollama.host must be an HTTP(S) URL")
        }
        var request = URLRequest(url: base.appendingPathComponent(endpoint), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let delegate = StreamDelegate()
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        task.resume()
        return try delegate.wait(host: host, endpoint: endpoint, task: task, timeout: timeout)
    }
}
