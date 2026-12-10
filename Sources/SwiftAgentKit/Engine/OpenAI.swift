import Foundation

/// An OpenAI-compatible HTTP chat-completions agent reusing SwiftAgent's workspace tool loop.
struct OpenAIAdapter: HarnessAdapter {
    let name = "openai"
    let configuration: Configuration
    var request: (String, [String: Any], TimeInterval) throws -> [String: Any]

    init(configuration: Configuration) {
        self.configuration = configuration
        self.request = { endpoint, body, timeout in
            var headers: [String: String] = [:]
            if let key = ProcessInfo.processInfo.environment[configuration.harness.openai.apiKeyEnv],
                !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                headers["Authorization"] = "Bearer " + key
            }
            return try OllamaHTTP.post(
                host: configuration.harness.openai.baseURL, endpoint: endpoint, body: body, timeout: timeout, headers: headers)
        }
    }

    func detect(in directory: URL) throws {
        guard let model = configuration.harness.openai.model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw AgentError.message("Set harness.openai.model in configuration or pass --openai-model NAME") }
        let host = URLComponents(string: configuration.harness.openai.baseURL)?.host?.lowercased() ?? ""
        let isLoopback = ["127.0.0.1", "localhost", "::1"].contains(host)
        let key = ProcessInfo.processInfo.environment[configuration.harness.openai.apiKeyEnv]?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if !isLoopback && (key == nil || key!.isEmpty) {
            throw AgentError.message("Set \(configuration.harness.openai.apiKeyEnv) in the environment for OpenAI harness")
        }
    }

    func run(prompt: String, cwd: URL, timeout: TimeInterval) throws -> CommandResult {
        guard let model = configuration.harness.openai.model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw AgentError.message("Set harness.openai.model or --openai-model NAME") }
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
            for _ in 0..<configuration.harness.openai.maxTurns {
                try tools.checkBudget()
                let payloadMessages = OllamaAdapter.compactMessages(
                    messages, contextLength: configuration.harness.openai.contextLength)
                let response = try request(
                    "chat/completions", ["model": model, "messages": payloadMessages, "tools": tools.schemas],
                    max(0.001, deadline - ProcessInfo.processInfo.systemUptime))
                try tools.checkBudget()
                guard let choices = response["choices"] as? [[String: Any]], let first = choices.first,
                    let message = first["message"] as? [String: Any], message["role"] as? String == "assistant"
                else { throw AgentError.message("OpenAI endpoint returned an incomplete or invalid chat response") }
                messages.append(message)
                if let rawCalls = message["tool_calls"], !(rawCalls is [[String: Any]]) {
                    throw AgentError.message("OpenAI endpoint returned invalid tool calls")
                }
                let calls = message["tool_calls"] as? [[String: Any]] ?? []
                if calls.isEmpty {
                    guard let content = message["content"] as? String,
                        !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else { throw AgentError.message("OpenAI endpoint returned neither tool calls nor a final response") }
                    return CommandResult(status: 0, output: content, timedOut: false)
                }
                guard calls.count <= 16 else { throw AgentError.message("Model requested more than 16 tools in one turn") }
                for call in calls {
                    try tools.checkBudget()
                    guard let function = call["function"] as? [String: Any], let name = function["name"] as? String else {
                        throw AgentError.message("OpenAI endpoint returned a malformed tool call")
                    }
                    let arguments: [String: Any]
                    if let rawDict = function["arguments"] as? [String: Any] {
                        arguments = rawDict
                    } else if let rawJSON = function["arguments"] as? String {
                        guard let parsed = try? JSONSerialization.jsonObject(with: Data(rawJSON.utf8)) as? [String: Any] else {
                            let callID = call["id"] as? String ?? name
                            messages.append([
                                "role": "tool", "tool_call_id": callID, "content": "Tool error: Invalid JSON tool arguments",
                            ])
                            continue
                        }
                        arguments = parsed
                    } else {
                        throw AgentError.message("OpenAI endpoint returned malformed tool arguments")
                    }
                    let output: String
                    do { output = try tools.execute(name, arguments: arguments) } catch {
                        try tools.checkBudget()
                        output = "Tool error: \(error)"
                    }
                    var toolMessage: [String: Any] = ["role": "tool", "content": OllamaTools.bounded(output)]
                    if let callID = call["id"] as? String { toolMessage["tool_call_id"] = callID }
                    messages.append(toolMessage)
                }
            }
            return CommandResult(
                status: 1,
                output: "OpenAI harness exceeded max turns (\(configuration.harness.openai.maxTurns)) without finishing",
                timedOut: false)
        } catch {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                return CommandResult(status: 1, output: "OpenAI iteration timed out", timedOut: true)
            }
            throw error
        }
    }
}
