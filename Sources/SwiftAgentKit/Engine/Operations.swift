import Foundation

public enum ExecutionWindow {
    public static func duration(_ value: String) throws -> TimeInterval {
        let units: [Character: Double] = ["s": 1, "m": 60, "h": 3600]
        guard let suffix = value.last, let multiplier = units[suffix], let number = Double(value.dropLast()), number.isFinite,
            number > 0, number * multiplier <= 604800
        else { throw AgentError.message("Duration requires a positive number followed by s, m or h (maximum 7 days)") }
        return number * multiplier
    }

    /// Calendar matching uses local time, advances missing DST times, and selects the first repeated time.
    public static func until(_ value: String, now: Date = Date(), calendar: Calendar = .current) throws -> Date {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isNumber) }), let hour = Int(parts[0]),
            let minute = Int(parts[1]), (0...23).contains(hour), (0...59).contains(minute),
            let date = calendar.nextDate(
                after: now, matching: DateComponents(hour: hour, minute: minute), matchingPolicy: .nextTime,
                repeatedTimePolicy: .first)
        else { throw AgentError.message("--until requires local time HH:MM") }
        return date
    }
}

public struct WorkspaceDiagnostics: Sendable {
    public let configuration: Configuration
    public let isGit: Bool
    public let harnesses: [String]
    public let reviewer: String?
    let workspaceRoot: URL
}

public struct DiagnosticCheckResult: Sendable {
    public let command: String
    public let status: Int32
    public let output: String
}

public struct CleanupReport: Codable, Sendable, Equatable {
    public let dryRun: Bool
    public let removedWorktrees: [String]
    public let removedArtifacts: [String]
}

extension Runner {
    /// Resolve the mission and probe every configured harness without executing an iteration.
    public func diagnose(at directory: URL) async throws -> WorkspaceDiagnostics {
        let workspace = try await Workspace.open(at: directory)
        let configuration = try Configuration.load(workspace: workspace, agent: agent)
        try configuration.validate(workspace: workspace)
        _ = try configuration.resolvedMission(workspace: workspace, agent: agent)
        let harnesses = try await Harnesses.selectAll(configuration: configuration, directory: workspace.root)
        let reviewer = try await Harnesses.selectReviewer(configuration: configuration, directory: workspace.root)
        try await reviewer?.detect(in: workspace.root)
        for harness in harnesses { try await harness.detect(in: workspace.root) }
        return WorkspaceDiagnostics(
            configuration: configuration, isGit: workspace.isGit, harnesses: harnesses.map(\.name), reviewer: reviewer?.name,
            workspaceRoot: workspace.root)
    }

    /// Execute resolved baseline and verification commands directly against the workspace for `doctor --check`.
    public func diagnoseChecks(
        at directory: URL, configuration: Configuration
    ) async throws -> (baseline: [DiagnosticCheckResult], verification: [DiagnosticCheckResult]) {
        let root = (try? await Workspace.open(at: directory).root) ?? directory
        let runner = CommandRunner()
        let verificationCommands = configuration.verificationCommands(at: root)
        let baselineCommands = configuration.baseline ?? verificationCommands
        func runAll(_ commands: [String]) async throws -> [DiagnosticCheckResult] {
            var results: [DiagnosticCheckResult] = []
            for command in commands {
                let result = try await runner.runAsync(
                    "/bin/sh", ["-c", command], cwd: root, timeout: configuration.limits.timeoutSeconds)
                results.append(DiagnosticCheckResult(command: command, status: result.status, output: result.output))
            }
            return results
        }
        let baselineResults = try await runAll(baselineCommands)
        let verificationResults =
            baselineCommands == verificationCommands ? baselineResults : try await runAll(verificationCommands)
        return (baselineResults, verificationResults)
    }
}
