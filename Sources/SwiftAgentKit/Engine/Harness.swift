import Foundation

public protocol HarnessAdapter: Sendable {
    var name: String { get }
    func detect(in directory: URL) async throws
    func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult
}

/// Each invocation is a new process; custom arguments never pass through a shell.
struct CommandAdapter: HarnessAdapter {
    let name: String
    let arguments: [String]
    let helpArguments: [String]?
    let requiredFlags: [String]?
    let capturesFinalMessage: Bool
    let isCustom: Bool
    init(
        name: String, arguments: [String], helpArguments: [String]? = nil, requiredFlags: [String]? = nil,
        capturesFinalMessage: Bool = false, isCustom: Bool = false
    ) {
        self.name = name
        self.arguments = arguments
        self.helpArguments = helpArguments
        self.requiredFlags = requiredFlags
        self.capturesFinalMessage = capturesFinalMessage
        self.isCustom = isCustom
    }
    func detect(in directory: URL) async throws {
        if isCustom {
            let executable = arguments[0]
            let paths =
                executable.hasPrefix("/")
                ? [executable]
                : (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map {
                    String($0) + "/" + executable
                }
            guard paths.contains(where: FileManager.default.isExecutableFile(atPath:)) else {
                throw AgentError.message("Cannot find custom executable: \(executable)")
            }
            return
        }
        let probe = helpArguments ?? [name, "--help"]
        let result = try await CommandRunner().runAsync("/usr/bin/env", probe, cwd: directory, timeout: 10)
        let flags = requiredFlags ?? arguments.dropFirst().filter { $0.hasPrefix("--") }
        guard result.status == 0, flags.allSatisfy(result.output.contains) else {
            throw AgentError.message(
                "Install a compatible \(name) CLI supporting \(arguments.dropFirst().joined(separator: " "))")
        }
    }
    func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult {
        let message =
            capturesFinalMessage
            ? FileManager.default.temporaryDirectory.appendingPathComponent("swag-" + name + "-" + UUID().uuidString) : nil
        defer { if let message { try? FileManager.default.removeItem(at: message) } }
        let expanded = arguments.map { argument in
            argument.components(separatedBy: "{prompt}").map { part in
                let value = part.replacingOccurrences(of: "{cwd}", with: cwd.path)
                return message.map { value.replacingOccurrences(of: "{output}", with: $0.path) } ?? value
            }.joined(separator: prompt)
        }
        let extraWritable = message.map { [$0.deletingLastPathComponent()] } ?? []
        let wrapped = try Sandbox.wrap(
            executable: "/usr/bin/env", arguments: expanded, mode: ExecutionContext.sandboxMode, workspace: cwd,
            extraWritablePaths: extraWritable)
        let result = try await CommandRunner().runAsync(
            wrapped.executable, wrapped.arguments, cwd: cwd, timeout: timeout, streamOutput: true)
        let usage = result.usage ?? Self.parseUsage(from: result.stdout, stderr: result.stderr)
        guard let message, let final = try? String(contentsOf: message, encoding: .utf8) else {
            return CommandResult(
                status: result.status, output: result.output, stdout: result.stdout, stderr: result.stderr,
                timedOut: result.timedOut, outputTruncated: result.outputTruncated, outputIsUTF8: result.outputIsUTF8,
                usage: usage)
        }
        return CommandResult(
            status: result.status, output: final, stdout: final, stderr: result.stderr, timedOut: result.timedOut, usage: usage)
    }

    /// Best-effort extraction of token usage from JSON or summary lines emitted by CLI harnesses.
    static func parseUsage(from stdout: String, stderr: String = "") -> TokenUsage? {
        func extractFromObject(_ object: [String: JSONValue]) -> TokenUsage? {
            let source = object["usage"]?.objectValue ?? object
            let input = source["input_tokens"]?.intValue ?? source["prompt_tokens"]?.intValue
            let output = source["output_tokens"]?.intValue ?? source["completion_tokens"]?.intValue
            guard input != nil || output != nil else { return nil }
            let turns = object["num_turns"]?.intValue ?? object["turns"]?.intValue ?? 1
            return TokenUsage(inputTokens: input ?? 0, outputTokens: output ?? 0, turns: max(1, turns))
        }
        for candidate in [stdout, stderr] where !candidate.isEmpty {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{"), let obj = try? JSONValue.decodeObject(from: Data(trimmed.utf8)),
                let usage = extractFromObject(obj)
            {
                return usage
            }
            for line in candidate.split(separator: "\n").reversed() {
                let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.hasPrefix("{"), let obj = try? JSONValue.decodeObject(from: Data(text.utf8)),
                    let usage = extractFromObject(obj)
                {
                    return usage
                }
            }
        }
        let combined = stderr + "\n" + stdout
        let pattern = try! NSRegularExpression(
            pattern: #"(?i)(?:input|prompt)[ _]tokens[:=\s]+([0-9,]+).*?(?:output|completion)[ _]tokens[:=\s]+([0-9,]+)"#)
        if let match = pattern.firstMatch(in: combined, range: NSRange(combined.startIndex..., in: combined)),
            let inRange = Range(match.range(at: 1), in: combined), let outRange = Range(match.range(at: 2), in: combined),
            let input = Int(combined[inRange].replacingOccurrences(of: ",", with: "")),
            let output = Int(combined[outRange].replacingOccurrences(of: ",", with: ""))
        {
            return TokenUsage(inputTokens: input, outputTokens: output, turns: 1)
        }
        return nil
    }
}

public enum Harnesses {
    public static var builtins: [any HarnessAdapter] { builtins(yolo: false) }

    /// Built-in harnesses and configured custom tools inspected by CLI status listings.
    public static func inspectable(configuration: Configuration = Configuration()) -> [any HarnessAdapter] {
        var list =
            builtins(yolo: false, configuration: configuration) + [
                OpenAIAdapter(configuration: configuration), AnthropicAdapter(configuration: configuration),
            ]
        for name in configuration.tools.keys.sorted() {
            guard let command = configuration.tools[name], (try? Configuration.validateToolCommand(command, name: name)) != nil
            else { continue }
            let adapter = CommandAdapter(name: name, arguments: command, isCustom: true)
            if let existing = list.firstIndex(where: { $0.name == name }) {
                list[existing] = adapter
            } else {
                list.append(adapter)
            }
        }
        return list
    }

    public static func builtins(yolo: Bool, configuration: Configuration = Configuration()) -> [any HarnessAdapter] {
        let codex =
            yolo
            ? ["codex", "exec", "--dangerously-bypass-approvals-and-sandbox"]
            : ["codex", "--ask-for-approval", "never", "exec", "--sandbox", "workspace-write"]
        let codexFlags = yolo ? ["--dangerously-bypass-approvals-and-sandbox"] : ["--sandbox"]
        return [
            CommandAdapter(
                name: "codex", arguments: codex + ["--cd", "{cwd}", "--output-last-message", "{output}", "{prompt}"],
                helpArguments: ["codex", "--ask-for-approval", "never", "exec", "--help"],
                requiredFlags: codexFlags + ["--cd", "--output-last-message"], capturesFinalMessage: true),
            CommandAdapter(
                name: "claude",
                arguments: ["claude", "--print"]
                    + (yolo ? ["--dangerously-skip-permissions"] : ["--permission-mode", "acceptEdits"]) + ["{prompt}"]),
            CommandAdapter(
                name: "pi", arguments: ["pi", "--print", "--no-session"] + (yolo ? ["--approve"] : []) + ["{prompt}"]),
            CommandAdapter(
                name: "opencode", arguments: ["opencode", "run"] + (yolo ? ["--auto"] : []) + ["{prompt}"],
                helpArguments: ["opencode", "run", "--help"]),
            CommandAdapter(
                name: "gemini", arguments: ["gemini", "--approval-mode", yolo ? "yolo" : "auto_edit", "--prompt", "{prompt}"],
                requiredFlags: ["--approval-mode", "--prompt", yolo ? "yolo" : "auto_edit"]),
            CommandAdapter(
                name: "agy",
                arguments: ["agy"] + (yolo ? ["--dangerously-skip-permissions"] : ["--mode", "accept-edits"]) + [
                    "--print", "{prompt}",
                ], requiredFlags: (yolo ? ["--dangerously-skip-permissions"] : ["--mode", "accept-edits"]) + ["--print"]),
            CommandAdapter(
                name: "copilot",
                arguments: ["copilot", "--silent"] + (yolo ? ["--yolo"] : ["--allow-tool", "write"]) + [
                    "--prompt", "{prompt}",
                ], requiredFlags: ["--silent", yolo ? "--yolo" : "--allow-tool", "--prompt"]),
            OllamaAdapter(configuration: configuration),
        ]
    }
    /// Ordered selection; detection of every adapter occurs before session execution.
    public static func selectAll(
        configuration: Configuration, directory: URL, yolo: Bool = false
    ) async throws -> [any HarnessAdapter] {
        guard let names = configuration.executor else {
            return [try await select(configuration: configuration, directory: directory, yolo: yolo)]
        }
        try configuration.validate()
        var selected: [any HarnessAdapter] = []
        for name in names {
            var single = configuration
            single.executor = [name]
            selected.append(try await select(configuration: single, directory: directory, yolo: yolo))
        }
        return selected
    }

    public static func select(
        configuration: Configuration, directory: URL, yolo: Bool = false
    ) async throws -> any HarnessAdapter {
        try configuration.validate()
        let adapters = builtins(yolo: yolo, configuration: configuration)
        if let name = configuration.executor?.first {
            if let command = configuration.tools[name] {
                guard !yolo else {
                    throw AgentError.message(
                        "--yolo only supports built-in harnesses; configure tools.\(name) explicitly for a custom tool")
                }
                try Configuration.validateToolCommand(command, name: name)
                return CommandAdapter(name: name, arguments: command, isCustom: true)
            }
            if name == "openai" {
                guard !yolo else {
                    throw AgentError.message("--yolo only supports built-in CLI harnesses; omit --yolo for openai")
                }
                return OpenAIAdapter(configuration: configuration)
            }
            if name == "anthropic" {
                guard !yolo else {
                    throw AgentError.message("--yolo only supports built-in CLI harnesses; omit --yolo for anthropic")
                }
                return AnthropicAdapter(configuration: configuration)
            }
            guard let adapter = adapters.first(where: { $0.name == name }) else {
                throw AgentError.message("Unknown harness: \(name)")
            }
            return adapter
        }
        if let adapter = await selectFirstAvailable(from: adapters, directory: directory) { return adapter }
        throw AgentError.message(
            "Install Codex, Claude Code, Pi, OpenCode, Gemini, Antigravity or Copilot, or configure Ollama, OpenAI, Anthropic or a custom harness"
        )
    }

    static func selectFirstAvailable(from adapters: [any HarnessAdapter], directory: URL) async -> (any HarnessAdapter)? {
        await withTaskGroup(of: (Int, Bool).self) { group in
            for (index, adapter) in adapters.enumerated() {
                group.addTask {
                    let available = (try? await adapter.detect(in: directory)) != nil
                    return (index, available)
                }
            }
            var outcomes = [Bool?](repeating: nil, count: adapters.count)
            for await (index, available) in group {
                outcomes[index] = available
                if let winner = firstResolvedWinner(in: outcomes) {
                    group.cancelAll()
                    return adapters[winner]
                }
            }
            return outcomes.firstIndex(of: true).map { adapters[$0] }
        }
    }

    private static func firstResolvedWinner(in outcomes: [Bool?]) -> Int? {
        for (index, outcome) in outcomes.enumerated() {
            guard let outcome else { return nil }
            if outcome { return index }
        }
        return nil
    }
}
