import Foundation

extension AgentCLI {
    static let runFlags: Set<String> = ["--skip-checks", "--yolo", "--force", "--verbose"]
    static let runValueOptions: Set<String> = [
        "--format", "--reviewer", "--duration", "--until", "--mode", "--sandbox", "--action", "--forge", "--delivery",
        "--branch", "--base", "--prompt", "--instructions", "--identity", "--ollama-model", "--ollama-host", "--openai-model",
        "--openai-host", "--openai-key-env", "--completion-criteria", "--mission", "--harness", "--count",
    ]

    static func detectStructuredFormat(in arguments: [String]) -> Bool {
        let normalized = CLIOptions.normalize(arguments)
        var index = 1
        var structured = false
        while index < normalized.count {
            let option = normalized[index]
            if option == "--format", index + 1 < normalized.count {
                structured = normalized[index + 1] == "jsonl"
                index += 2
            } else if runValueOptions.contains(option) {
                index += 2
            } else {
                index += 1
            }
        }
        return structured
    }

    static func runCommand(
        args rawArgs: [String], directory: URL, agent: AgentDefinition, runner: Runner,
        writeEvent: @escaping (ExecutionEvent) -> Void, setStructured: (Bool) -> Void
    ) async throws -> Int32 {
        let args = CLIOptions.normalize(rawArgs)
        var structuredOutput = detectStructuredFormat(in: args)
        setStructured(structuredOutput)
        func report(_ message: String) { if !structuredOutput { print(message) } }
        var configuration = try Configuration.load(workspace: Workspace(at: directory), agent: agent)
        var yolo = false
        var force = false
        var skipChecks = false
        var verbose = false
        var deadline: Date?
        var options: Set<String> = []
        var index = 1
        while index < args.count {
            let option = args[index]
            options.insert(option)
            index += 1
            if runFlags.contains(option) {
                switch option {
                case "--skip-checks": skipChecks = true
                case "--yolo": yolo = true
                case "--force": force = true
                case "--verbose": verbose = true
                default: break
                }
                continue
            }
            guard index < args.count else {
                throw AgentError.message("Unknown or incomplete option: \(option). See \(agent.executableName) run --help.")
            }
            let value = args[index]
            index += 1
            switch option {
            case "--format":
                guard ["text", "jsonl"].contains(value) else { throw AgentError.message("--format must be text or jsonl") }
                structuredOutput = value == "jsonl"
                setStructured(structuredOutput)
            case "--reviewer": configuration.reviewer = value
            case "--duration", "--until":
                guard deadline == nil else { throw AgentError.message("Specify only one execution window") }
                deadline =
                    try option == "--duration"
                    ? Date().addingTimeInterval(ExecutionWindow.duration(value)) : ExecutionWindow.until(value)
            case "--mode":
                guard let mode = ExecutionMode(rawValue: value) else {
                    throw AgentError.message("--mode must be standard, io, or tasks")
                }
                configuration.workspace.mode = mode
            case "--sandbox":
                guard let sandbox = SandboxMode(rawValue: value) else {
                    throw AgentError.message("--sandbox must be off or workspace")
                }
                configuration.workspace.sandbox = sandbox
            case "--action":
                guard let action = GitAction(rawValue: value) else {
                    throw AgentError.message("--action must be commit, push, or pr")
                }
                configuration.git.action = action
            case "--forge":
                guard let forge = GitForge(rawValue: value) else {
                    throw AgentError.message("--forge must be auto, github, or gitlab")
                }
                configuration.git.forge = forge
            case "--delivery":
                guard let delivery = Delivery(rawValue: value) else {
                    throw AgentError.message("--delivery must be local or git")
                }
                configuration.workspace.delivery = delivery
            case "--branch": configuration.git.branch = value
            case "--base": configuration.git.base = value
            case "--prompt":
                guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AgentError.message("--prompt requires a nonempty path")
                }
                configuration.mission.prompt = URL(fileURLWithPath: value, relativeTo: directory).standardizedFileURL.path
            case "--instructions": configuration.instructions = value
            case "--identity": configuration.git.identity = value
            case "--ollama-model": configuration.providers.ollama.model = value
            case "--ollama-host": configuration.providers.ollama.host = value
            case "--openai-model": configuration.providers.openai.model = value
            case "--openai-host": configuration.providers.openai.baseURL = value
            case "--openai-key-env": configuration.providers.openai.apiKeyEnv = value
            case "--completion-criteria": configuration.mission.completionCriteria = value
            case "--mission":
                configuration.mission.name = value
                configuration.mission.prompt = nil
            case "--harness":
                configuration.executor = value.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            case "--count":
                guard let count = Int(value), count > 0 else { throw AgentError.message("--count requires a positive integer") }
                configuration.limits.maxIterations = count
            default:
                throw AgentError.message("Unknown or incomplete option: \(option). See \(agent.executableName) run --help.")
            }
        }
        guard !(options.contains("--mission") && options.contains("--prompt")) else {
            throw AgentError.message("Choose --mission or --prompt")
        }
        if !skipChecks { warnIfVerificationIsUnset(configuration, directory: directory, agent: agent) }
        if yolo { report("YOLO mode enabled.") }
        let request = RunRequest(
            directory: directory, configuration: configuration, deadline: deadline, force: force, skipChecks: skipChecks,
            yolo: yolo, verbose: verbose)
        let liveOutput: (@Sendable (String) -> Void)?
        if verbose && !structuredOutput {
            liveOutput = { @Sendable chunk in FileHandle.standardError.write(Data(chunk.utf8)) }
        } else {
            liveOutput = nil
        }
        let result = try await runner.execute(
            request, onEvent: { event in if structuredOutput { writeEvent(event) } },
            onHarnessesSelected: { names in
                report("Harnesses: \(names.joined(separator: ", ")). Up to \(configuration.limits.maxIterations) iterations…")
            }, onProgress: { message in FileHandle.standardError.write(Data((message + "\n").utf8)) }, onOutput: liveOutput
        ) { record in
            report("\(record.outcome) on \(record.branch)\(record.commit.map { " (\($0))" } ?? "") [\(record.harness)]")
            if let checkout = record.checkout, record.delivery == .local && !record.paths.isEmpty && record.succeeded {
                report("Changes left in \(checkout)")
            }
            if let url = record.pullRequest { report("Pull request: \(url)") }
            if let finished = record.finished {
                let phases = [
                    "Setup", "Baseline", "Harness", "Review", "Verification", "Independent review", "Publication", "Cleanup",
                ]
                let timings = phases.compactMap { phase in
                    record.phaseSeconds[phase].map { "\(phase): \(String(format: "%.1fs", $0))" }
                }
                report(
                    "Time: \(String(format: "%.1fs", finished.timeIntervalSince(record.started))) (\(timings.joined(separator: ", ")))"
                )
            }
            if let usage = record.usage {
                report("Usage: \(usage.turns) turn(s), \(usage.inputTokens) input / \(usage.outputTokens) output tokens")
            }
            if let review = record.review { report("Review [\(review.harness)]: \(review.outcome) — \(review.reason)") }
            if let detail = record.detail { report(detail) }
        }
        guard CLISignals.requested == 0, result.stopReason != .cancelled else { return 130 }
        let records = result.records
        guard let record = records.last else {
            report(
                result.stopReason == .queueEmpty ? "No tasks remain." : "Execution window ended before an iteration started.")
            return 0
        }
        let changes = records.filter { $0.succeeded && !$0.paths.isEmpty }.count
        let failures = records.filter { !$0.succeeded || $0.terminal }.count
        report("Completed \(records.count) iteration(s): \(changes) change(s), \(failures) failure(s).")
        if record.outcome == .completed, !record.terminal {
            report(configuration.workspace.mode == .tasks ? "Task completed." : "Mission completed.")
        }
        if records.count < configuration.limits.maxIterations {
            switch result.stopReason {
            case .saturationLimit:
                report("Stopped after \(configuration.limits.saturationLimit) consecutive attempts without a candidate.")
            case .failureLimit: report("Stopped after \(configuration.limits.failureLimit) consecutive failures.")
            default: break
            }
        }
        if record.terminal { return 1 }
        if !record.succeeded { return 1 }
        return 0
    }
}
