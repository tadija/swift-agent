import Foundation

extension AgentCLI {
    static let runFlags: Set<String> = [
        "--tasks", "--skip-checks", "--yolo", "--force", "--verbose", "--stream", "--resume", "--trust-workspace",
        "--no-workspace-config",
    ]
    static let runValueOptions: Set<String> = [
        "--format", "--reviewer", "--duration", "--until", "--mode", "--sandbox", "--action", "--forge", "--delivery",
        "--branch", "--base", "--instructions", "--identity", "--ollama-model", "--ollama-host", "--openai-model",
        "--openai-host", "--openai-key-env", "--anthropic-model", "--anthropic-host", "--anthropic-key-env", "--gemini-model",
        "--gemini-host", "--gemini-key-env", "--completion", "--mission", "--flow", "--stage", "--harness", "--count",
    ]

    static func detectStructuredFormat(in arguments: [String]) -> Bool {
        let normalized = CLIOptions.normalize(arguments)
        var index = 1
        var structured = false
        while index < normalized.count {
            let option = normalized[index]
            if option == "--" { break }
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

    static func detectWorkspaceTrustFlags(in arguments: [String]) -> (trust: Bool, ignore: Bool) {
        let normalized = CLIOptions.normalize(arguments)
        var index = 1
        var trust = false
        var ignore = false
        while index < normalized.count {
            let option = normalized[index]
            if option == "--" { break }
            if option == "--trust-workspace" {
                trust = true
                index += 1
            } else if option == "--no-workspace-config" {
                ignore = true
                index += 1
            } else if runValueOptions.contains(option) {
                index += 2
            } else {
                index += 1
            }
        }
        return (trust, ignore)
    }

    static func runCommand(
        args rawArgs: [String], directory: URL, agent: AgentDefinition, runner: Runner,
        writeEvent: @escaping (ExecutionEvent) -> Void, setStructured: (Bool) -> Void
    ) async throws -> Int32 {
        let args = CLIOptions.normalize(rawArgs)
        var structuredOutput = detectStructuredFormat(in: args)
        setStructured(structuredOutput)
        func report(_ message: String) {
            guard !structuredOutput else { return }
            // Write directly to stdout so piped reports stay ordered with stderr progress without stdio buffering.
            FileHandle.standardOutput.write(Data((message + "\n").utf8))
        }
        let workspace = try await Workspace.open(at: directory)
        let trustFlags = detectWorkspaceTrustFlags(in: args)
        let ignoreWorkspaceConfig = trustFlags.ignore
        let trustWorkspaceFlag = trustFlags.trust
        if ignoreWorkspaceConfig && trustWorkspaceFlag {
            throw AgentError.message("Choose either --trust-workspace or --no-workspace-config, not both")
        }
        let requireTrusted = ProcessInfo.processInfo.environment["SWAG_REQUIRE_TRUSTED_WORKSPACE"] == "1"
        var configuration = try Configuration.load(
            workspace: workspace, agent: agent, includeWorkspaceConfig: !ignoreWorkspaceConfig,
            requireTrustedWorkspaceConfig: requireTrusted && !trustWorkspaceFlag)
        let workspaceConfigRisks =
            ignoreWorkspaceConfig || trustWorkspaceFlag
            ? [] : (try Configuration.workspaceConfigRisks(workspace: workspace, agent: agent))
        var yolo = false
        var force = false
        var skipChecks = false
        var verbose = false
        var stream = false
        var resume = false
        var deadline: Date?
        var selectedFlow: String?
        var startStage: String?
        var options: Set<String> = []
        var index = 1
        while index < args.count {
            let option = args[index]
            if option == "--" {
                index += 1
                if index < args.count { throw AgentError.message("Unexpected positional argument after '--': \(args[index])") }
                break
            }
            options.insert(option)
            index += 1
            if runFlags.contains(option) {
                switch option {
                case "--tasks": configuration.tasks.enabled = true
                case "--skip-checks": skipChecks = true
                case "--yolo": yolo = true
                case "--force": force = true
                case "--verbose": verbose = true
                case "--stream": stream = true
                case "--resume": resume = true
                case "--trust-workspace", "--no-workspace-config": break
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
                    throw AgentError.message("--mode must be standard or io")
                }
                configuration.workspace.mode = mode
            case "--sandbox":
                guard let sandbox = SandboxMode(rawValue: value) else {
                    throw AgentError.message("--sandbox must be off, workspace, strict, or container")
                }
                configuration.workspace.sandbox = sandbox
            case "--action":
                guard let action = GitAction(rawValue: value) else {
                    throw AgentError.message("--action must be commit, push, pr, or squash")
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
            case "--instructions": configuration.instructions = value
            case "--identity": configuration.git.identity = value
            case "--ollama-model": configuration.providers.ollama.model = value
            case "--ollama-host": configuration.providers.ollama.host = value
            case "--openai-model": configuration.providers.openai.model = value
            case "--openai-host": configuration.providers.openai.baseURL = value
            case "--openai-key-env": configuration.providers.openai.apiKeyEnv = value
            case "--anthropic-model": configuration.providers.anthropic.model = value
            case "--anthropic-host": configuration.providers.anthropic.baseURL = value
            case "--anthropic-key-env": configuration.providers.anthropic.apiKeyEnv = value
            case "--gemini-model": configuration.providers.gemini.model = value
            case "--gemini-host": configuration.providers.gemini.baseURL = value
            case "--gemini-key-env": configuration.providers.gemini.apiKeyEnv = value
            case "--completion": configuration.mission.completion = value
            case "--mission":
                guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AgentError.message("--mission requires a nonempty name or path")
                }
                let candidateURL = URL(fileURLWithPath: value, relativeTo: directory).standardizedFileURL
                var isDir: ObjCBool = false
                let existsAsFile =
                    FileManager.default.fileExists(atPath: candidateURL.path, isDirectory: &isDir) && !isDir.boolValue
                if value.hasSuffix(".md") || value.contains("/") || value.contains("\\") || existsAsFile {
                    configuration.mission.prompt = candidateURL.path
                    configuration.mission.name = nil
                } else {
                    configuration.mission.name = value
                    configuration.mission.prompt = nil
                }
            case "--flow": selectedFlow = value
            case "--stage":
                guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AgentError.message("--stage requires a nonempty stage name")
                }
                startStage = value
            case "--harness":
                configuration.executor = value.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            case "--count":
                guard let count = Int(value), count > 0 else { throw AgentError.message("--count requires a positive integer") }
                configuration.limits.maxIterations = count
            default:
                throw AgentError.message("Unknown or incomplete option: \(option). See \(agent.executableName) run --help.")
            }
        }
        guard !(options.contains("--mission") && options.contains("--flow")) else {
            throw AgentError.message("Choose either --mission or --flow, not both")
        }
        guard !(options.contains("--tasks") && options.contains("--flow")) else {
            throw AgentError.message("Choose either --tasks or --flow, not both")
        }
        if resume && (options.contains("--mission") || options.contains("--tasks")) {
            throw AgentError.message("--resume can only be used with multi-stage flows (omit --mission and --tasks)")
        }
        if startStage != nil && selectedFlow == nil { throw AgentError.message("--stage requires --flow NAME|PATH") }
        if resume && startStage != nil { throw AgentError.message("Choose either --resume or --stage, not both") }
        if !skipChecks { warnIfVerificationIsUnset(configuration, directory: workspace.root, agent: agent) }
        if !structuredOutput { warnIfWorkspaceConfigHasRisks(workspaceConfigRisks, agent: agent) }
        if yolo { report("YOLO mode enabled.") }
        let liveOutput: (@Sendable (String) -> Void)? =
            stream && !structuredOutput ? { @Sendable chunk in FileHandle.standardError.write(Data(chunk.utf8)) } : nil
        let runStarted = Date()
        func reportIteration(_ record: Record) {
            if record.outcome == .committed {
                report("Commit: \(record.branch)\(record.commit.map { " (\($0.prefix(12)))" } ?? "") [\(record.harness)]")
            } else {
                report(
                    "\(record.outcome) on \(record.branch)\(record.commit.map { " (\($0.prefix(12)))" } ?? "") [\(record.harness)]"
                )
            }
            if let commit = record.commit, let message = try? workspace.git(["log", "-1", "--format=%B", commit]) {
                let lines = message.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                let body = lines.dropFirst().filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                report(lines.first ?? "")
                if verbose { for line in body { report("  " + line) } }
            } else if verbose, let task = record.task {
                let lines = task.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter {
                    !$0.isEmpty && $0 != "SWIFT_AGENT_MISSION_COMPLETE"
                }
                if let first = lines.first {
                    report("Summary: \(first)")
                    for line in lines.dropFirst().filter({ $0.hasPrefix("- ") }) { report("  " + line) }
                }
            }
            if let checkout = record.checkout, record.delivery == .local && !record.paths.isEmpty && record.succeeded {
                report("Changes left in \(checkout)")
            }
            if let url = record.pullRequest { report("Pull request: \(url)") }
            for archive in record.archivedFiles { report("Archived: \(archive)") }
            if let finished = record.finished {
                let phases = [
                    "Setup", "Baseline", "Harness", "Review", "Verification", "Independent review", "Publication", "Cleanup",
                ]
                let timings = phases.compactMap { phase in record.phaseSeconds[phase].map { "\(phase): \(formatDuration($0))" }
                }
                report(
                    "Time: \(formatDuration(finished.timeIntervalSince(record.started))) (\(timings.joined(separator: ", ")))")
            }
            if let usage = record.usage { report("Usage: \(usage.formattedSummary)") }
            if let review = record.review { report("Review [\(review.harness)]: \(review.outcome) — \(review.reason)") }
            if let detail = record.detail { report(detail) }
        }
        func reportTotal() {
            let finished = Date()
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let start = formatter.string(from: runStarted)
            var end = formatter.string(from: finished)
            if end.prefix(10) == start.prefix(10) { end = String(end.dropFirst(11)) }
            report("Started \(start), finished \(end) (total \(formatDuration(finished.timeIntervalSince(runStarted)))).")
        }
        if selectedFlow != nil || resume {
            let flow: Flow
            if let selectedFlow {
                let candidateURL = URL(fileURLWithPath: selectedFlow, relativeTo: directory).standardizedFileURL
                if selectedFlow.hasSuffix(".json") || selectedFlow.contains("/")
                    || FileManager.default.fileExists(atPath: candidateURL.path)
                {
                    flow = try Flows.load(at: candidateURL, origin: "file")
                } else {
                    flow = try Flows.named(selectedFlow, workspace: workspace, agent: agent)
                }
            } else {
                guard let saved = try await runner.flowStatusAsync(at: directory), saved.status != .completed else {
                    throw AgentError.message(
                        "No incomplete flow checkpoint found to resume. Pass --flow NAME to start a new flow.")
                }
                if let sourcePath = saved.sourcePath, FileManager.default.fileExists(atPath: sourcePath) {
                    flow = try Flows.load(at: URL(fileURLWithPath: sourcePath), origin: "file")
                } else {
                    flow = try Flows.named(saved.flowName, workspace: workspace, agent: agent)
                }
            }
            if !options.contains("--delivery"), let flowDelivery = flow.delivery {
                configuration.workspace.delivery = flowDelivery
            }
            if options.contains("--count") {
                guard (1...200).contains(configuration.limits.maxIterations) else {
                    throw AgentError.message("--count for flows must be between 1 and 200")
                }
                configuration.limits.maxFlowStageIterations = configuration.limits.maxIterations
            }
            let finalActionOverride: FlowFinalAction?
            if options.contains("--action") {
                switch configuration.git.action {
                case .commit: finalActionOverride = FlowFinalAction.none
                case .squash: finalActionOverride = .squash
                case .push: finalActionOverride = .push
                case .pr: finalActionOverride = .pr
                }
            } else {
                finalActionOverride = nil
            }
            let flowResult = try await runner.executeFlow(
                FlowRunRequest(
                    directory: directory, flow: flow, configuration: configuration, deadline: deadline, force: force,
                    skipChecks: skipChecks, yolo: yolo, verbose: verbose, finalActionOverride: finalActionOverride,
                    resume: resume, stage: startStage), onEvent: { event in if structuredOutput { writeEvent(event) } },
                onStageStart: { stage, idx, total in
                    report("\n=== Flow \(flow.name) — Stage \(idx)/\(total): \(stage.name) (max \(stage.maxIterations)) ===")
                },
                onProgress: { message in
                    let separator = message.hasPrefix("Iteration ") ? "\n" : ""
                    FileHandle.standardError.write(Data((separator + message + "\n").utf8))
                }, onOutput: liveOutput, onIteration: reportIteration)
            guard CLISignals.requested == 0 else {
                reportTotal()
                return 130
            }
            let allRecords = flowResult.stages.flatMap(\.result.records)
            let completedStages =
                flowResult.checkpoint?.stages.filter { $0.status == .completed }.count
                ?? flowResult.stages.filter(\.succeeded).count
            report("")
            report(
                "Flow \(flowResult.flowName) \(flowResult.succeeded ? "completed" : "stopped"): \(completedStages)/\(flow.stages.count) stage(s) completed, \(allRecords.count) iteration(s)."
            )
            if !flowResult.succeeded, let failed = flowResult.stages.last(where: { !$0.succeeded }) {
                let reason = failed.result.stopReason
                if reason == .iterationLimit, failed.result.records.last?.succeeded == true {
                    report("Stage '\(failed.name)' hit its iteration limit without claiming SWIFT_AGENT_MISSION_COMPLETE.")
                } else {
                    report("Stage '\(failed.name)' stopped (\(reason.rawValue)).")
                }
            }
            if !flowResult.succeeded {
                report("Resume with: \(agent.executableName) run --flow \(flowResult.flowName) --resume")
            }
            let usages = allRecords.compactMap(\.usage)
            if !usages.isEmpty {
                let totalCached = usages.compactMap(\.cachedInputTokens).reduce(0, +)
                let sessionUsage = TokenUsage(
                    inputTokens: usages.reduce(0) { $0 + $1.inputTokens },
                    outputTokens: usages.reduce(0) { $0 + $1.outputTokens }, turns: usages.reduce(0) { $0 + $1.turns },
                    cachedInputTokens: totalCached > 0 ? totalCached : nil)
                report("Session usage: \(sessionUsage.formattedSummary).")
            }
            reportTotal()
            if let squash = flowResult.squashResult {
                report("Squashed \(squash.sourceBranch) into \(squash.targetBranch) (\(squash.commit.prefix(12))).")
                if let subject = squash.message.split(separator: "\n").first { report("Commit: \(subject)") }
            }
            if let pr = flowResult.pullRequest { report("Pull request: \(pr)") }
            return flowResult.succeeded ? 0 : 1
        }
        let request = RunRequest(
            directory: directory, configuration: configuration, deadline: deadline, force: force, skipChecks: skipChecks,
            yolo: yolo, verbose: verbose)
        let result = try await runner.execute(
            request, onEvent: { event in if structuredOutput { writeEvent(event) } },
            onHarnessesSelected: { names in
                report("Harnesses: \(names.joined(separator: ", ")). Up to \(configuration.limits.maxIterations) iterations…")
            },
            onProgress: { message in
                // Separate iterations so multi-iteration runs read as distinct blocks.
                let separator = message.hasPrefix("Iteration ") ? "\n" : ""
                FileHandle.standardError.write(Data((separator + message + "\n").utf8))
            }, onOutput: liveOutput, onIteration: reportIteration)
        guard CLISignals.requested == 0, result.stopReason != .cancelled else {
            reportTotal()
            return 130
        }
        let records = result.records
        guard let record = records.last else {
            report(
                result.stopReason == .queueEmpty ? "No tasks remain." : "Execution window ended before an iteration started.")
            return 0
        }
        let changes = records.filter { $0.succeeded && !$0.paths.isEmpty }.count
        let failures = records.filter { !$0.succeeded || $0.terminal }.count
        report("")
        report("Completed \(records.count) iteration(s): \(changes) change(s), \(failures) failure(s).")
        let usages = records.compactMap(\.usage)
        if !usages.isEmpty {
            let totalCached = usages.compactMap(\.cachedInputTokens).reduce(0, +)
            let sessionUsage = TokenUsage(
                inputTokens: usages.reduce(0) { $0 + $1.inputTokens }, outputTokens: usages.reduce(0) { $0 + $1.outputTokens },
                turns: usages.reduce(0) { $0 + $1.turns }, cachedInputTokens: totalCached > 0 ? totalCached : nil)
            report("Session usage: \(sessionUsage.formattedSummary).")
        }
        reportTotal()
        if record.outcome == .completed, !record.terminal {
            report(configuration.tasks.enabled ? "Task completed." : "Mission completed.")
        }
        if let squashCommit = result.squashCommit {
            let target = configuration.git.base ?? "base"
            report("Squashed into \(target) (\(squashCommit.prefix(12))).")
        }
        if records.count < configuration.limits.maxIterations {
            switch result.stopReason {
            case .saturationLimit:
                report("Stopped after \(configuration.limits.saturationLimit) consecutive attempts without a candidate.")
            case .failureLimit: report("Stopped after \(configuration.limits.failureLimit) consecutive failures.")
            case .tokenBudget:
                if let budget = configuration.limits.maxTokens {
                    report("Stopped after reaching the session token budget (\(budget) tokens).")
                }
            default: break
            }
        }
        if record.terminal { return 1 }
        if !record.succeeded { return 1 }
        return 0
    }

    /// Human-readable duration: `12.3s` under a minute, then `4m 05s` or `1h 02m 03s`.
    static func formatDuration(_ seconds: TimeInterval) -> String {
        guard seconds >= 60 else { return String(format: "%.1fs", max(0, seconds)) }
        let total = Int(seconds.rounded())
        let (hours, minutes, secs) = (total / 3600, total % 3600 / 60, total % 60)
        return hours > 0 ? String(format: "%dh %02dm %02ds", hours, minutes, secs) : String(format: "%dm %02ds", minutes, secs)
    }
}
