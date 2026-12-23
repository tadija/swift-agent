import Foundation

extension AgentCLI {
    struct HarnessStatusReport: Codable, Sendable {
        let name: String
        let available: Bool
        let detail: String?
    }

    struct MissionSummaryReport: Codable, Sendable {
        let name: String
        let origin: String
        let summary: String
        let sourcePath: String?
        let completion: String?
    }

    struct DiagnosticCheckReport: Codable, Sendable {
        let command: String
        let status: Int32
        let output: String
    }

    struct DoctorReport: Codable, Sendable {
        let workspace: String
        let isGit: Bool
        let missionConfigured: Bool
        let missionWarning: String?
        let workspaceConfigWarnings: [WorkspaceConfigRisk]
        let harnesses: [String]
        let reviewer: String?
        let baseline: [String]
        let verification: [String]
        let baselineResults: [DiagnosticCheckReport]?
        let verificationResults: [DiagnosticCheckReport]?
    }

    struct PruneReport: Codable, Sendable { let pruned: Int }

    static func configCommand(args: [String], directory: URL, agent: AgentDefinition, runner: Runner) async throws {
        guard args == ["config"] || args == ["config", "--prompt"] else {
            throw AgentError.message("Use config or config --prompt")
        }
        if args == ["config", "--prompt"] {
            print(try await runner.promptAsync(at: directory))
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let workspace = try await Workspace.open(at: directory)
        print(
            String(
                decoding: try encoder.encode(Configuration.load(workspace: workspace, agent: agent).effective(agent: agent)),
                as: UTF8.self))
    }

    static func missionCommand(args: [String], directory: URL, agent: AgentDefinition) async throws {
        let (format, remaining) = try CLIOptions.extractFormat(from: Array(args.dropFirst()))
        guard remaining.count == 1 else { throw AgentError.message("Use mission list or mission NAME") }
        let workspace = try await Workspace.open(at: directory)
        if remaining[0] != "list" {
            guard format == .text else { throw AgentError.message("--format json is supported only with mission list") }
            let mission = try Missions.named(remaining[0], workspace: workspace, agent: agent)
            FileHandle.standardError.write(
                Data("Mission: \(mission.name) [\(mission.origin)]\(mission.sourcePath.map { " " + $0 } ?? "")\n".utf8))
            print(mission.markdown)
            return
        }
        let discovered = try Missions.discover(workspace: workspace, agent: agent)
        if format == .json {
            let report = discovered.map {
                MissionSummaryReport(
                    name: $0.name, origin: $0.origin, summary: $0.summary, sourcePath: $0.sourcePath, completion: $0.completion)
            }
            print(try CLIOptions.encodeJSON(report))
        } else {
            for mission in discovered { print("\(mission.name) [\(mission.origin)]: \(mission.summary)") }
        }
    }

    static func harnessCommand(args: [String], directory: URL, agent: AgentDefinition) async throws {
        let (format, remaining) = try CLIOptions.extractFormat(from: Array(args.dropFirst()))
        guard remaining.isEmpty else { throw AgentError.message("Use harness or harness --format json") }
        let configuration: Configuration
        let probeDirectory: URL
        if let repository = try? await Workspace.open(at: directory) {
            configuration = try Configuration.load(workspace: repository, agent: agent)
            probeDirectory = repository.root
        } else {
            configuration = Configuration(agent: agent)
            probeDirectory = directory
        }
        let adapters = Harnesses.inspectable(configuration: configuration)
        let statuses = await withTaskGroup(of: (Int, HarnessStatusReport).self) { group in
            for (index, adapter) in adapters.enumerated() {
                group.addTask {
                    do {
                        try await adapter.detect(in: probeDirectory)
                        return (index, HarnessStatusReport(name: adapter.name, available: true, detail: nil))
                    } catch {
                        return (
                            index, HarnessStatusReport(name: adapter.name, available: false, detail: String(describing: error))
                        )
                    }
                }
            }
            var ordered = [HarnessStatusReport?](repeating: nil, count: adapters.count)
            for await (index, report) in group { ordered[index] = report }
            return ordered.compactMap { $0 }
        }
        if format == .json {
            print(try CLIOptions.encodeJSON(statuses))
        } else {
            for status in statuses {
                if status.available {
                    print("\(status.name): available")
                } else {
                    print("\(status.name): unavailable (\(status.detail ?? ""))")
                }
            }
        }
    }

    static func doctorCommand(
        args: [String], directory: URL, agent: AgentDefinition, runner: Runner, userDirectory: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> Int32 {
        let (format, remaining) = try CLIOptions.extractFormat(from: Array(args.dropFirst()))
        var runChecks = false
        var trustWorkspace = false
        var ignoreWorkspaceConfig = false
        for token in remaining {
            switch token {
            case "--check": runChecks = true
            case "--trust-workspace": trustWorkspace = true
            case "--no-workspace-config": ignoreWorkspaceConfig = true
            default:
                throw AgentError.message("Use doctor [--check] [--trust-workspace | --no-workspace-config] [--format json]")
            }
        }
        let trust = try WorkspaceTrustPolicy.resolve(
            trustWorkspace: trustWorkspace, ignoreWorkspaceConfig: ignoreWorkspaceConfig, environment: environment)
        let diagnostics = try await runner.diagnose(
            at: directory, userDirectory: userDirectory, includeWorkspaceConfig: trust.includeWorkspaceConfig,
            requireTrustedWorkspaceConfig: runChecks && trust.requireTrustedWorkspaceConfig)
        let workspaceRoot = diagnostics.workspaceRoot
        let configuration = diagnostics.configuration
        let workspaceConfigWarnings = trust.suppressRiskWarnings ? [] : diagnostics.workspaceConfigWarnings
        if format == .text {
            if let missionWarning = diagnostics.missionWarning {
                FileHandle.standardError.write(Data("Warning: \(missionWarning)\n".utf8))
            }
            warnIfWorkspaceConfigHasRisks(workspaceConfigWarnings, agent: agent)
            warnIfVerificationIsUnset(configuration, directory: workspaceRoot, agent: agent)
        }
        let verificationCommands = configuration.verificationCommands(at: workspaceRoot)
        let baselineCommands = configuration.baseline ?? verificationCommands
        var baselineResults: [DiagnosticCheckResult]?
        var verificationResults: [DiagnosticCheckResult]?
        var exitCode: Int32 = 0
        if runChecks {
            let results = try await runner.diagnoseChecks(at: workspaceRoot, configuration: configuration)
            baselineResults = results.baseline
            verificationResults = results.verification
            if (results.baseline + results.verification).contains(where: { $0.status != 0 }) { exitCode = 1 }
        }
        if format == .json {
            let report = DoctorReport(
                workspace: workspaceRoot.path, isGit: diagnostics.isGit, missionConfigured: diagnostics.missionConfigured,
                missionWarning: diagnostics.missionWarning, workspaceConfigWarnings: workspaceConfigWarnings,
                harnesses: diagnostics.harnesses, reviewer: diagnostics.reviewer, baseline: baselineCommands,
                verification: verificationCommands,
                baselineResults: baselineResults?.map {
                    DiagnosticCheckReport(command: $0.command, status: $0.status, output: $0.output)
                },
                verificationResults: verificationResults?.map {
                    DiagnosticCheckReport(command: $0.command, status: $0.status, output: $0.output)
                })
            print(try CLIOptions.encodeJSON(report))
        } else {
            func describe(_ commands: [String]?) -> String? {
                commands.map { $0.isEmpty ? "skipped" : $0.joined(separator: "; ") }
            }
            let workspaceKind = diagnostics.isGit ? "Git" : "ordinary directory"
            let statusHeader =
                diagnostics.missionConfigured
                ? "Workspace (\(workspaceKind)) and mission OK." : "Workspace (\(workspaceKind)) OK (no mission configured)."
            print(
                "\(statusHeader) Harnesses: \(diagnostics.harnesses.joined(separator: ", ")). Baseline: \(describe(configuration.baseline) ?? "same as verification"). Verification: \(describe(configuration.verification) ?? (!verificationCommands.isEmpty ? "swift test (automatic)" : "skipped"))"
            )
            if let baselineResults, let verificationResults {
                for item in baselineResults { print("[baseline] \(item.command): exit \(item.status)") }
                for item in verificationResults { print("[verification] \(item.command): exit \(item.status)") }
            }
        }
        return exitCode
    }

    static func historyCommand(args: [String], directory: URL, runner: Runner) async throws {
        let (format, remaining) = try CLIOptions.extractFormat(from: Array(args.dropFirst()))
        var limit: Int?
        var pruneCount: Int?
        if remaining.count == 2, remaining[0] == "--limit" {
            guard let value = Int(remaining[1]), value > 0 else {
                throw AgentError.message("--limit requires a positive integer")
            }
            limit = value
        } else if remaining.count == 2, remaining[0] == "--prune" {
            guard let value = Int(remaining[1]), value >= 0 else {
                throw AgentError.message("--prune requires a non-negative integer")
            }
            pruneCount = value
        } else if !remaining.isEmpty {
            throw AgentError.message("Use history [--limit N | --prune N] [--format json]")
        }
        if let pruneCount {
            let removed = try await runner.pruneHistoryAsync(at: directory, keeping: pruneCount)
            if format == .json {
                print(try CLIOptions.encodeJSON(PruneReport(pruned: removed)))
            } else {
                print("Pruned \(removed) historical record(s).")
            }
        } else {
            let records = try await runner.historyAsync(at: directory, limit: limit)
            if format == .json {
                print(try CLIOptions.encodeJSON(records))
            } else {
                for record in records {
                    print(
                        "\(record.started) \(record.outcome) \(record.branch) \(record.commit ?? "") [\(record.harness)] [\(record.id)]\(record.review.map { " [review: " + $0.outcome + "]" } ?? "")"
                    )
                }
            }
        }
    }

    static func statusCommand(args: [String], directory: URL, agent: AgentDefinition, runner: Runner) async throws {
        let (format, remaining) = try CLIOptions.extractFormat(from: Array(args.dropFirst()))
        guard remaining.isEmpty else { throw AgentError.message("Use status or status --format json") }
        let record = try await runner.statusAsync(at: directory)
        if format == .json {
            print(try CLIOptions.encodeJSON(record))
            return
        }
        let flow = try? await runner.flowStatusAsync(at: directory)
        if let record {
            print(
                "Session: \(record.sessionID)\nBranch: \(record.branch)\nOutcome: \(record.outcome)\nHarness: \(record.harness)"
            )
            print(
                "Delivery: \(record.delivery.rawValue). Mode: \(record.mode.rawValue). Git action: \(record.gitAction?.rawValue ?? "none")"
            )
            if let checkout = record.checkout { print("Checkout: \(checkout)") }
            if let url = record.pullRequest { print("Pull request: \(url)") }
            if let taskPath = record.taskPath { print("Task: \(taskPath)") }
            if let usage = record.usage { print("Usage: \(usage.formattedSummary)") }
            if let review = record.review { print("Review [\(review.harness)]: \(review.outcome) — \(review.reason)") }
            if let phase = record.phase { print("Phase: \(phase)") }
            if let commit = record.commit { print("Commit candidate: \(commit)") }
            if let logPath = record.logPath { print("Log: \(logPath)") }
            for archive in record.archivedFiles { print("Archived: \(archive)") }
            if let detail = record.detail { print(detail) }
        } else if flow == nil {
            print("No \(agent.name) sessions recorded for this repository.")
        }
        if let flow, flow.status != .completed || record == nil || flow.updated >= (record?.started ?? .distantPast) {
            let completed = flow.stages.filter { $0.status == .completed }.count
            let stageNote = flow.currentStageName.map { " — stage: \($0)" } ?? ""
            print(
                "Flow: \(flow.flowName) (\(flow.status.rawValue), \(completed)/\(flow.stages.count) stage(s) completed\(stageNote))"
            )
            if let branch = flow.branch {
                print("Flow branch: \(branch)\(flow.base.map { " -> \($0)" } ?? "") (onComplete: \(flow.finalAction.rawValue))")
            }
            if let detail = flow.detail { print("Flow detail: \(detail)") }
            if flow.status != .completed { print("Resume flow: \(agent.executableName) run --flow \(flow.flowName) --resume") }
        }
    }

    static func logsCommand(args rawArgs: [String], directory: URL, agent: AgentDefinition, runner: Runner) async throws {
        let args = CLIOptions.normalize(Array(rawArgs.dropFirst()))
        var id: String?
        var tail: Int?
        var showChecks = false
        var index = 0
        while index < args.count {
            let token = args[index]
            if token == "--checks" {
                showChecks = true
                index += 1
            } else if token == "--tail" {
                guard index + 1 < args.count, let count = Int(args[index + 1]), count > 0 else {
                    throw AgentError.message("--tail requires a positive integer")
                }
                tail = count
                index += 2
            } else if token.hasPrefix("-") {
                throw AgentError.message("Unknown logs option: \(token). Use logs [ITERATION_ID] [--tail N] [--checks]")
            } else if id == nil {
                id = token
                index += 1
            } else {
                throw AgentError.message("Use logs [ITERATION_ID] [--tail N] [--checks]")
            }
        }
        guard let record = try await runner.recordAsync(id: id, at: directory) else {
            print("No \(agent.name) sessions recorded for this repository.")
            return
        }
        if showChecks {
            let sections: [(String, [Check])] = [("baseline", record.baselineChecks), ("verification", record.checks)]
            var lines: [String] = ["Iteration: \(record.id) (\(record.outcome))"]
            var anyChecks = false
            for (kind, checks) in sections {
                for check in checks {
                    anyChecks = true
                    lines.append("[\(kind)] \(check.command) (exit \(check.status))")
                    let trimmed = check.output.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { lines.append(trimmed) }
                }
            }
            if !anyChecks { lines.append("No checks recorded for iteration \(record.id).") }
            let output = lines.joined(separator: "\n")
            print(applyTail(output, lines: tail))
            return
        }
        guard let content = try await runner.logAsync(for: record, at: directory), !content.isEmpty else {
            print("No saved log for iteration \(record.id) (\(record.outcome)).")
            return
        }
        print(applyTail(content, lines: tail))
    }

    static func applyTail(_ text: String, lines: Int?) -> String {
        guard let lines else { return text }
        let split = text.split(separator: "\n", omittingEmptySubsequences: false)
        return split.suffix(lines).joined(separator: "\n")
    }
}
