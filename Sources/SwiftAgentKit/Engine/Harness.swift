import Foundation
import Synchronization

public protocol HarnessAdapter: Sendable {
    var name: String { get }
    func detect(in directory: URL) async throws
    func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult
}

/// Each invocation is a new process; custom arguments never pass through a shell.
struct CommandAdapter: HarnessAdapter {
    /// Delivery mechanism used when a prompt exceeds `argvPromptByteLimit` to avoid `ARG_MAX` / `E2BIG`.
    enum LargePromptFallback: Sendable, Equatable {
        case stdin([String])
        case promptFile([String])
        case streamJSON([String])

        var arguments: [String] {
            switch self {
            case .stdin(let args), .promptFile(let args), .streamJSON(let args): return args
            }
        }
    }

    /// Threshold (bytes) above which built-in harnesses switch from argv to a large-prompt fallback to avoid E2BIG.
    static let defaultArgvPromptByteLimit = 65_536

    let name: String
    let arguments: [String]
    let helpArguments: [String]?
    let requiredFlags: [String]?
    let capturesFinalMessage: Bool
    let parsesStreamJSON: Bool
    let isCustom: Bool
    let largePromptFallback: LargePromptFallback?
    let argvPromptByteLimit: Int
    init(
        name: String, arguments: [String], helpArguments: [String]? = nil, requiredFlags: [String]? = nil,
        capturesFinalMessage: Bool = false, parsesStreamJSON: Bool = false, isCustom: Bool = false,
        largePromptFallback: LargePromptFallback? = nil, argvPromptByteLimit: Int = CommandAdapter.defaultArgvPromptByteLimit
    ) {
        self.name = name
        self.arguments = arguments
        self.helpArguments = helpArguments
        self.requiredFlags = requiredFlags
        self.capturesFinalMessage = capturesFinalMessage
        self.parsesStreamJSON = parsesStreamJSON
        self.isCustom = isCustom
        self.largePromptFallback = largePromptFallback
        self.argvPromptByteLimit = argvPromptByteLimit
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
        let isContainer = ExecutionContext.sandboxMode == .container
        let activeFallback: LargePromptFallback? = (prompt.utf8.count > argvPromptByteLimit) ? largePromptFallback : nil
        let activeArguments = activeFallback?.arguments ?? arguments
        let usesPromptFile = activeArguments.contains { $0.contains("{prompt_file}") }
        let usesStdinSentinel = activeArguments.contains("{stdin}")

        let invocationStage: URL?
        if capturesFinalMessage || usesPromptFile {
            invocationStage = try PrivateFiles.createDirectory(prefix: "swag-harness")
        } else {
            invocationStage = nil
        }
        defer { if let invocationStage { try? FileManager.default.removeItem(at: invocationStage) } }

        let message: URL?
        if capturesFinalMessage, let invocationStage {
            message = invocationStage.appendingPathComponent("swag-" + name + "-" + UUID().uuidString)
        } else {
            message = nil
        }

        let promptFile: URL?
        if usesPromptFile, let invocationStage {
            let url = invocationStage.appendingPathComponent("swag-prompt-" + UUID().uuidString + ".md")
            try PrivateFiles.writeFile(Data(prompt.utf8), to: url)
            promptFile = url
        } else {
            promptFile = nil
        }

        let stdinData: Data?
        switch activeFallback {
        case .stdin: stdinData = Data(prompt.utf8)
        case .streamJSON: stdinData = try Self.encodeStreamJSONUserEvent(prompt)
        case .promptFile, .none: stdinData = usesStdinSentinel ? Data(prompt.utf8) : nil
        }
        let effectiveCwdPath = isContainer ? "/workspace" : cwd.path
        let effectiveOutputPath = message.map { isContainer ? "/swag-io/" + $0.lastPathComponent : $0.path }
        let effectivePromptFilePath = promptFile.map { isContainer ? "/swag-io/" + $0.lastPathComponent : $0.path }
        let expanded: [String] = activeArguments.compactMap { argument in
            if argument == "{stdin}" { return nil }
            return argument.components(separatedBy: "{prompt}").map { part in
                var value = part.replacingOccurrences(of: "{cwd}", with: effectiveCwdPath)
                if let effectiveOutputPath { value = value.replacingOccurrences(of: "{output}", with: effectiveOutputPath) }
                if let effectivePromptFilePath {
                    value = value.replacingOccurrences(of: "{prompt_file}", with: effectivePromptFilePath)
                }
                return value
            }.joined(separator: prompt)
        }
        let extraWritable: [URL] = (capturesFinalMessage ? invocationStage.map { [$0] } : nil) ?? []
        let extraReadable: [URL] = (!capturesFinalMessage && usesPromptFile ? invocationStage.map { [$0] } : nil) ?? []
        let containerMounts: [(host: URL, container: String)] =
            (isContainer ? invocationStage.map { [($0, "/swag-io")] } : nil) ?? []
        let usesStreamJSON: Bool
        if case .streamJSON = activeFallback { usesStreamJSON = true } else { usesStreamJSON = parsesStreamJSON }
        #if os(macOS)
            let allowTempDirectory = ExecutionContext.sandboxAllowHostTempDirectory
            let extraEnvironment: [String: String] =
                (!allowTempDirectory && !isContainer && ExecutionContext.sandboxMode != .off)
                ? ["TMPDIR": cwd.standardizedFileURL.resolvingSymlinksInPath().path] : [:]
        #else
            let allowTempDirectory = true
            let extraEnvironment: [String: String] = [:]
        #endif
        let wrapped = try Sandbox.wrap(
            executable: "/usr/bin/env", arguments: expanded, mode: ExecutionContext.sandboxMode, workspace: cwd,
            extraWritablePaths: extraWritable, extraReadablePaths: extraReadable, allowTempDirectory: allowTempDirectory,
            containerMounts: containerMounts)
        let result: CommandResult
        if usesStreamJSON, let upstreamOutput = ExecutionContext.onOutput {
            let filter = Self.makeStreamJSONOutputFilter(forwardingTo: upstreamOutput)
            result = try await ExecutionContext.$onOutput.withValue(filter.receive) {
                try await CommandRunner().runAsync(
                    wrapped.executable, wrapped.arguments, cwd: cwd, timeout: timeout, environment: extraEnvironment,
                    streamOutput: true, stdinData: stdinData)
            }
            filter.flush()
        } else {
            result = try await CommandRunner().runAsync(
                wrapped.executable, wrapped.arguments, cwd: cwd, timeout: timeout, environment: extraEnvironment,
                streamOutput: true, stdinData: stdinData)
        }
        let usage = result.usage ?? Self.parseUsage(from: result.stdout, stderr: result.stderr)
        if result.status == 0, usesStreamJSON, let decoded = Self.parseStreamJSON(from: result.stdout) {
            return CommandResult(
                status: result.status, output: decoded.finalResponse, stdout: decoded.finalResponse, stderr: result.stderr,
                timedOut: result.timedOut, outputTruncated: result.outputTruncated, outputIsUTF8: result.outputIsUTF8,
                usage: usage, transcript: decoded.transcript)
        }
        guard let message, let final = try? String(contentsOf: message, encoding: .utf8) else {
            return CommandResult(
                status: result.status, output: result.output, stdout: result.stdout, stderr: result.stderr,
                timedOut: result.timedOut, outputTruncated: result.outputTruncated, outputIsUTF8: result.outputIsUTF8,
                usage: usage)
        }
        return CommandResult(
            status: result.status, output: final, stdout: final, stderr: result.stderr, timedOut: result.timedOut, usage: usage)
    }

    /// Returns a read-only / non-YOLO copy of built-in CLI harness arguments for squash message synthesis.
    /// Custom tools keep their configured arguments and rely on mandatory OS/container sandboxing.
    func confinedForSquashSynthesis() -> CommandAdapter {
        guard !isCustom else { return self }
        func sanitize(_ args: [String]) -> [String] {
            var result: [String] = []
            var index = 0
            switch name {
            case "codex":
                if args.count >= 3, args[0] == "codex", args[1] == "exec",
                    args[2] == "--dangerously-bypass-approvals-and-sandbox"
                {
                    result += ["codex", "--ask-for-approval", "never", "exec", "--sandbox", "read-only"]
                    index = 3
                }
                while index < args.count {
                    let token = args[index]
                    if token == "--dangerously-bypass-approvals-and-sandbox" {
                        index += 1
                    } else if token == "--sandbox", index + 1 < args.count {
                        result += ["--sandbox", "read-only"]
                        index += 2
                    } else if token.hasPrefix("--sandbox=") {
                        result.append("--sandbox=read-only")
                        index += 1
                    } else {
                        result.append(token)
                        index += 1
                    }
                }
                if !result.contains("--skip-git-repo-check"), let execIndex = result.firstIndex(of: "exec") {
                    result.insert("--skip-git-repo-check", at: result.index(after: execIndex))
                }
            case "claude":
                while index < args.count {
                    let token = args[index]
                    if token == "--dangerously-skip-permissions" {
                        index += 1
                    } else if token == "--permission-mode", index + 1 < args.count {
                        index += 2
                    } else if token.hasPrefix("--permission-mode=") {
                        index += 1
                    } else {
                        result.append(token)
                        index += 1
                    }
                }
            case "agy":
                while index < args.count {
                    let token = args[index]
                    if token == "--dangerously-skip-permissions" {
                        index += 1
                    } else if token == "--mode", index + 1 < args.count {
                        index += 2
                    } else if token.hasPrefix("--mode=") {
                        index += 1
                    } else {
                        result.append(token)
                        index += 1
                    }
                }
            case "copilot":
                while index < args.count {
                    let token = args[index]
                    if token == "--yolo" || token == "--allow-all-tools" {
                        index += 1
                    } else if token == "--allow-tool", index + 1 < args.count {
                        index += 2
                    } else if token.hasPrefix("--allow-tool=") {
                        index += 1
                    } else {
                        result.append(token)
                        index += 1
                    }
                }
            case "pi": result = args.filter { $0 != "--approve" }
            case "opencode": result = args.filter { $0 != "--auto" }
            default: result = args
            }
            return result
        }
        let sanitizedFallback: LargePromptFallback? = largePromptFallback.map { fallback in
            switch fallback {
            case .stdin(let args): return .stdin(sanitize(args))
            case .promptFile(let args): return .promptFile(sanitize(args))
            case .streamJSON(let args): return .streamJSON(sanitize(args))
            }
        }
        return CommandAdapter(
            name: name, arguments: sanitize(arguments), helpArguments: helpArguments, requiredFlags: requiredFlags,
            capturesFinalMessage: capturesFinalMessage, parsesStreamJSON: parsesStreamJSON, isCustom: isCustom,
            largePromptFallback: sanitizedFallback, argvPromptByteLimit: argvPromptByteLimit)
    }

    /// Minimal per-CLI state/cache directories that built-in harnesses require to initialize under OS sandboxing
    /// during squash commit-message synthesis. Custom tools receive no extra writable paths.
    func squashStateWritablePaths() -> [String] {
        guard !isCustom else { return [] }
        switch name {
        case "codex": return ["~/.codex"]
        case "claude": return ["~/.claude"]
        case "agy": return ["~/.gemini"]
        case "pi": return ["~/.pi"]
        case "opencode": return ["~/.local/share/opencode", "~/.cache/opencode"]
        case "copilot": return ["~/.copilot"]
        default: return []
        }
    }

    static func encodeStreamJSONUserEvent(_ prompt: String) throws -> Data {
        let payload: [String: Any] = ["event": "user", "message": ["content": prompt]]
        var data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        data.append(0x0A)
        return data
    }

    private final class StreamJSONOutputFilter: Sendable {
        private let buffer = Mutex("")
        private let upstream: @Sendable (String) -> Void

        init(upstream: @escaping @Sendable (String) -> Void) { self.upstream = upstream }

        func receive(_ chunk: String) {
            let lines: [String] = buffer.withLock { pending in
                pending.append(chunk)
                var completed: [String] = []
                while let newline = pending.firstIndex(of: "\n") {
                    completed.append(String(pending[..<newline]))
                    pending.removeSubrange(...newline)
                }
                return completed
            }
            for line in lines { emit(line: line, trailingNewline: true) }
        }

        func flush() {
            let remaining = buffer.withLock { pending -> String in
                let value = pending
                pending.removeAll(keepingCapacity: false)
                return value
            }
            if !remaining.isEmpty { emit(line: remaining, trailingNewline: false) }
        }

        private func emit(line: String, trailingNewline: Bool) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{"), let obj = try? JSONValue.decodeObject(from: Data(trimmed.utf8)),
                let event = obj["event"]?.stringValue
            {
                if event == "step_update", let step = obj["step_update"]?.objectValue,
                    step["step_type"]?.stringValue == "agent_response", let delta = step["text_delta"]?.stringValue,
                    !delta.isEmpty
                {
                    upstream(delta)
                }
                return
            }
            if !line.isEmpty { upstream(trailingNewline ? line + "\n" : line) }
        }
    }

    private static func makeStreamJSONOutputFilter(
        forwardingTo upstream: @escaping @Sendable (String) -> Void
    ) -> StreamJSONOutputFilter { StreamJSONOutputFilter(upstream: upstream) }

    /// Extract the final response and full readable transcript from `agy --output-format stream-json` NDJSON output.
    /// When multiple `agent_response` steps are present, returns the last non-empty step as `finalResponse` so
    /// intermediate tool-turn narration does not pollute commit subjects or completion detection.
    static func parseStreamJSON(from stdout: String) -> (finalResponse: String, transcript: String)? {
        var stepOrder: [Int] = []
        var stepTexts: [Int: String] = [:]
        var resultResponse: String?
        for line in stdout.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"), let obj = try? JSONValue.decodeObject(from: Data(trimmed.utf8)) else { continue }
            switch obj["event"]?.stringValue {
            case "step_update":
                guard let step = obj["step_update"]?.objectValue, step["step_type"]?.stringValue == "agent_response",
                    let stepIndex = step["step_index"]?.intValue, let delta = step["text_delta"]?.stringValue
                else { continue }
                if stepTexts[stepIndex] == nil { stepOrder.append(stepIndex) }
                stepTexts[stepIndex, default: ""].append(delta)
            case "result":
                if let result = obj["result"]?.objectValue, let response = result["response"]?.stringValue {
                    resultResponse = response
                }
            default: break
            }
        }
        let nonEmptySteps = stepOrder.sorted().compactMap { index -> String? in
            guard let text = stepTexts[index], !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return text
        }
        if let lastStep = nonEmptySteps.last {
            let transcript =
                (resultResponse.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 })
                ?? nonEmptySteps.joined(separator: "\n")
            return (finalResponse: lastStep, transcript: transcript)
        }
        if let resultResponse { return (finalResponse: resultResponse, transcript: resultResponse) }
        return nil
    }

    /// Extract the final response text from `agy --output-format stream-json` NDJSON output.
    static func parseStreamJSONResponse(from stdout: String) -> String? { parseStreamJSON(from: stdout)?.finalResponse }

    /// Best-effort extraction of token usage from JSON or summary lines emitted by CLI harnesses.
    static func parseUsage(from stdout: String, stderr: String = "") -> TokenUsage? {
        func extractFromObject(_ object: [String: JSONValue]) -> TokenUsage? {
            let container = object["result"]?.objectValue ?? object
            let source = container["usage"]?.objectValue ?? container
            let input = source["input_tokens"]?.intValue ?? source["prompt_tokens"]?.intValue
            let output = source["output_tokens"]?.intValue ?? source["completion_tokens"]?.intValue
            guard input != nil || output != nil else { return nil }
            let cached =
                source["cache_read_input_tokens"]?.intValue ?? source["cached_input_tokens"]?.intValue ?? source[
                    "cache_read_tokens"]?.intValue ?? source["prompt_tokens_details"]?["cached_tokens"]?.intValue
            let turns = container["num_turns"]?.intValue ?? container["turns"]?.intValue ?? 1
            return TokenUsage(
                inputTokens: input ?? 0, outputTokens: output ?? 0, turns: max(1, turns), cachedInputTokens: cached)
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
        if let match = Self.usageSummaryPattern.firstMatch(in: combined, range: NSRange(combined.startIndex..., in: combined)),
            let inRange = Range(match.range(at: 1), in: combined), let outRange = Range(match.range(at: 2), in: combined),
            let input = Int(combined[inRange].replacingOccurrences(of: ",", with: "")),
            let output = Int(combined[outRange].replacingOccurrences(of: ",", with: ""))
        {
            return TokenUsage(inputTokens: input, outputTokens: output, turns: 1)
        }
        return nil
    }

    private static let usageSummaryPattern = try! NSRegularExpression(
        pattern: #"(?i)(?:input|prompt)[ _]tokens[:=\s]+([0-9,]+).*?(?:output|completion)[ _]tokens[:=\s]+([0-9,]+)"#)
}

public enum Harnesses {
    public static var builtins: [any HarnessAdapter] { builtins(yolo: false) }

    /// Built-in harnesses and configured custom tools inspected by CLI status listings.
    public static func inspectable(configuration: Configuration = Configuration()) -> [any HarnessAdapter] {
        var list =
            builtins(yolo: false, configuration: configuration) + [
                OpenAIAdapter(configuration: configuration), AnthropicAdapter(configuration: configuration),
                GeminiAdapter(configuration: configuration),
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
        func extra(_ name: String) -> [String] { configuration.harnessArgs[name] ?? [] }
        let codex =
            yolo
            ? ["codex", "exec", "--dangerously-bypass-approvals-and-sandbox"]
            : ["codex", "--ask-for-approval", "never", "exec", "--sandbox", "workspace-write"]
        let codexFlags = yolo ? ["--dangerously-bypass-approvals-and-sandbox"] : ["--sandbox"]
        let claudeModeFlags = yolo ? ["--dangerously-skip-permissions"] : ["--permission-mode", "acceptEdits"]
        let piYoloFlags = yolo ? ["--approve"] : []
        let opencodeYoloFlags = yolo ? ["--auto"] : []
        let agyModeFlags = yolo ? ["--dangerously-skip-permissions"] : ["--mode", "accept-edits"]
        let copilotModeFlags = yolo ? ["--yolo"] : ["--allow-tool", "write"]
        return [
            CommandAdapter(
                name: "codex",
                arguments: codex + extra("codex") + ["--cd", "{cwd}", "--output-last-message", "{output}", "{prompt}"],
                helpArguments: ["codex", "--ask-for-approval", "never", "exec", "--help"],
                requiredFlags: codexFlags + ["--cd", "--output-last-message"], capturesFinalMessage: true,
                largePromptFallback: .stdin(
                    codex + extra("codex") + ["--cd", "{cwd}", "--output-last-message", "{output}", "-"])),
            CommandAdapter(
                name: "claude", arguments: ["claude", "--print"] + claudeModeFlags + extra("claude") + ["{prompt}"],
                requiredFlags: ["--print"] + claudeModeFlags.filter { $0.hasPrefix("--") },
                largePromptFallback: .stdin(["claude", "--print"] + claudeModeFlags + extra("claude"))),
            CommandAdapter(
                name: "pi", arguments: ["pi", "--print", "--no-session"] + piYoloFlags + extra("pi") + ["{prompt}"],
                requiredFlags: ["--print", "--no-session"] + piYoloFlags,
                largePromptFallback: .stdin(["pi", "--print", "--no-session"] + piYoloFlags + extra("pi"))),
            CommandAdapter(
                name: "opencode", arguments: ["opencode", "run"] + opencodeYoloFlags + extra("opencode") + ["{prompt}"],
                helpArguments: ["opencode", "run", "--help"], requiredFlags: opencodeYoloFlags,
                largePromptFallback: .promptFile(
                    ["opencode", "run"] + opencodeYoloFlags + extra("opencode") + [
                        "--file", "{prompt_file}", "Follow all instructions in the attached prompt file.",
                    ])),
            CommandAdapter(
                name: "agy",
                arguments: ["agy"] + agyModeFlags + extra("agy") + ["--output-format", "stream-json", "--print", "{prompt}"],
                requiredFlags: agyModeFlags.filter { $0.hasPrefix("--") } + ["--output-format", "--print"],
                parsesStreamJSON: true,
                largePromptFallback: .streamJSON(
                    ["agy"] + agyModeFlags + extra("agy") + ["--input-format", "stream-json", "--output-format", "stream-json"])
            ),
            CommandAdapter(
                name: "copilot",
                arguments: ["copilot", "--silent"] + copilotModeFlags + extra("copilot") + ["--prompt", "{prompt}"],
                requiredFlags: ["--silent"] + copilotModeFlags.filter { $0.hasPrefix("--") } + ["--prompt"],
                largePromptFallback: .stdin(["copilot", "--silent"] + copilotModeFlags + extra("copilot"))),
            OllamaAdapter(configuration: configuration),
        ]
    }
    /// Preferred built-in CLI harnesses rotated automatically when `executor` is unset.
    static let defaultAutoDetectOrder = ["codex", "claude", "agy"]

    /// Error reported when automatic harness discovery finds no installed CLI or configured provider.
    static let unavailableHarnessMessage =
        "Install Codex, Claude Code, Pi, OpenCode, Antigravity or Copilot, or configure Ollama, OpenAI, Anthropic, Gemini or a custom harness"

    /// Ordered selection; detection of every adapter occurs before session execution.
    public static func selectAll(
        configuration: Configuration, directory: URL, yolo: Bool = false
    ) async throws -> [any HarnessAdapter] {
        try configuration.validate()
        guard let names = configuration.executor else {
            let adapters = builtins(yolo: yolo, configuration: configuration)
            let selected = await selectDefaultAvailable(from: adapters, directory: directory)
            guard !selected.isEmpty else { throw AgentError.message(unavailableHarnessMessage) }
            return selected
        }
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
            if name == "gemini" {
                guard !yolo else {
                    throw AgentError.message("--yolo only supports built-in CLI harnesses; omit --yolo for gemini")
                }
                return GeminiAdapter(configuration: configuration)
            }
            guard let adapter = adapters.first(where: { $0.name == name }) else {
                throw AgentError.message("Unknown harness: \(name)")
            }
            return adapter
        }
        let ordered = prioritizedAdapters(from: adapters)
        if let adapter = await selectFirstAvailable(from: ordered, directory: directory) { return adapter }
        throw AgentError.message(unavailableHarnessMessage)
    }

    private static func prioritizedAdapters(
        from adapters: [any HarnessAdapter], preferred: [String] = defaultAutoDetectOrder
    ) -> [any HarnessAdapter] {
        let preferredAdapters = preferred.compactMap { name in adapters.first { $0.name == name } }
        let preferredNames = Set(preferredAdapters.map(\.name))
        let fallbackAdapters = adapters.filter { !preferredNames.contains($0.name) }
        return preferredAdapters + fallbackAdapters
    }

    /// Auto-detect all available harnesses from `preferred` (in order); if none are available, fall back to the first
    /// available among the remaining adapters.
    static func selectDefaultAvailable(
        from adapters: [any HarnessAdapter], preferred: [String] = defaultAutoDetectOrder, directory: URL
    ) async -> [any HarnessAdapter] {
        let preferredAdapters = preferred.compactMap { name in adapters.first { $0.name == name } }
        let preferredNames = Set(preferredAdapters.map(\.name))
        let fallbackAdapters = adapters.filter { !preferredNames.contains($0.name) }
        if !preferredAdapters.isEmpty {
            let availablePreferred = await withTaskGroup(of: (Int, Bool).self) { group in
                for (index, adapter) in preferredAdapters.enumerated() {
                    group.addTask {
                        let available = (try? await adapter.detect(in: directory)) != nil
                        return (index, available)
                    }
                }
                var winners: [Int] = []
                for await (index, available) in group where available { winners.append(index) }
                return winners.sorted().map { preferredAdapters[$0] }
            }
            if !availablePreferred.isEmpty { return availablePreferred }
        }
        if let fallback = await selectFirstAvailable(from: fallbackAdapters, directory: directory) { return [fallback] }
        return []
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
