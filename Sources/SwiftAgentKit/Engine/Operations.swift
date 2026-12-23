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
    public let missionConfigured: Bool
    public let missionWarning: String?
    public let workspaceConfigWarnings: [WorkspaceConfigRisk]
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

enum WorkspaceCleanup {
    static let worktreePrefixes = ["worktree-", "verify-"]
    static let artifactPrefixes = [
        "review-", "checks-", "proposal-", "io-", "snapshot-", "paths-", "patch-", "pr-", "flow-pr-",
    ]

    static func collectCandidates(in directory: URL) throws -> (worktrees: [URL], artifacts: [URL]) {
        let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).sorted {
            $0.lastPathComponent < $1.lastPathComponent
        }
        var worktrees: [URL] = []
        var artifacts: [URL] = []
        for url in entries {
            let name = url.lastPathComponent
            if worktreePrefixes.contains(where: name.hasPrefix) {
                worktrees.append(url)
            } else if artifactPrefixes.contains(where: name.hasPrefix) {
                artifacts.append(url)
            }
        }
        return (worktrees, artifacts)
    }
    struct Plan {
        let isGit: Bool
        let dryRun: Bool
        let worktrees: [URL]
        let artifacts: [URL]

        init(repo: Workspace, store: StateStore, dryRun: Bool) throws {
            let candidates = try WorkspaceCleanup.collectCandidates(in: store.directory)
            self.isGit = repo.isGit
            self.dryRun = dryRun
            self.worktrees = candidates.worktrees
            self.artifacts = candidates.artifacts
        }

        var gitWorktreesToRemove: [URL] { (!dryRun && isGit) ? worktrees : [] }

        func finishRemovingFiles() throws -> CleanupReport {
            if !dryRun {
                let fm = FileManager.default
                if !isGit { for url in worktrees { try fm.removeItem(at: url) } }
                for url in artifacts { try fm.removeItem(at: url) }
            }
            return CleanupReport(
                dryRun: dryRun, removedWorktrees: worktrees.map(\.path), removedArtifacts: artifacts.map(\.path))
        }
    }
}

extension Runner {
    private func openWorkspaceLock(for repo: Workspace) throws -> RepositoryLock {
        try RepositoryLock(at: repo.commonDirectory.appendingPathComponent(agent.executableName + ".lock"))
    }

    private func loadRecord(id: String?, from store: StateStore) throws -> Record? {
        if let id { return try store.record(matchingID: id) }
        return try store.latest
    }

    public func status(at directory: URL, dataDirectory: URL? = nil) throws -> Record? {
        try StateStore(repository: Workspace(at: directory), dataDirectory: dataDirectory, agent: agent).latest
    }

    public func statusAsync(at directory: URL, dataDirectory: URL? = nil) async throws -> Record? {
        try await StateStore.openAsync(repository: Workspace.open(at: directory), dataDirectory: dataDirectory, agent: agent)
            .latest
    }

    public func flowStatus(at directory: URL, dataDirectory: URL? = nil) throws -> FlowCheckpoint? {
        try StateStore(repository: Workspace(at: directory), dataDirectory: dataDirectory, agent: agent).flowCheckpoint
    }

    public func flowStatusAsync(at directory: URL, dataDirectory: URL? = nil) async throws -> FlowCheckpoint? {
        try await StateStore.openAsync(repository: Workspace.open(at: directory), dataDirectory: dataDirectory, agent: agent)
            .flowCheckpoint
    }

    private func writeStopMarker(for repo: Workspace) throws {
        do {
            let lock = try openWorkspaceLock(for: repo)
            lock.release()
            throw AgentError.message("No active agent run for this workspace")
        } catch AgentError.workspaceBusy {}
        try Data().write(to: repo.commonDirectory.appendingPathComponent(agent.executableName + ".stop"), options: .atomic)
    }

    public func stop(at directory: URL) throws { try writeStopMarker(for: try Workspace(at: directory)) }

    public func stopAsync(at directory: URL) async throws { try writeStopMarker(for: try await Workspace.open(at: directory)) }

    public func history(at directory: URL, dataDirectory: URL? = nil, limit: Int? = nil) throws -> [Record] {
        try StateStore(repository: Workspace(at: directory), dataDirectory: dataDirectory, agent: agent).history(limit: limit)
    }

    public func historyAsync(at directory: URL, dataDirectory: URL? = nil, limit: Int? = nil) async throws -> [Record] {
        try await StateStore.openAsync(repository: Workspace.open(at: directory), dataDirectory: dataDirectory, agent: agent)
            .history(limit: limit)
    }

    public func record(id: String? = nil, at directory: URL, dataDirectory: URL? = nil) throws -> Record? {
        try loadRecord(
            id: id, from: try StateStore(repository: Workspace(at: directory), dataDirectory: dataDirectory, agent: agent))
    }

    public func recordAsync(id: String? = nil, at directory: URL, dataDirectory: URL? = nil) async throws -> Record? {
        let store = try await StateStore.openAsync(
            repository: Workspace.open(at: directory), dataDirectory: dataDirectory, agent: agent)
        return try loadRecord(id: id, from: store)
    }

    public func log(for record: Record, at directory: URL, dataDirectory: URL? = nil) throws -> String? {
        try StateStore(repository: Workspace(at: directory), dataDirectory: dataDirectory, agent: agent).loadLog(for: record)
    }

    public func logAsync(for record: Record, at directory: URL, dataDirectory: URL? = nil) async throws -> String? {
        try await StateStore.openAsync(repository: Workspace.open(at: directory), dataDirectory: dataDirectory, agent: agent)
            .loadLog(for: record)
    }

    @discardableResult public func pruneHistory(at directory: URL, dataDirectory: URL? = nil, keeping count: Int) throws -> Int
    { try StateStore(repository: Workspace(at: directory), dataDirectory: dataDirectory, agent: agent).prune(keeping: count) }

    @discardableResult public func pruneHistoryAsync(
        at directory: URL, dataDirectory: URL? = nil, keeping count: Int
    ) async throws -> Int {
        try await StateStore.openAsync(repository: Workspace.open(at: directory), dataDirectory: dataDirectory, agent: agent)
            .prune(keeping: count)
    }

    /// Inspect or remove abandoned disposable worktrees and temporary staging artifacts for a workspace.
    /// Refuses to run while an active agent session holds the workspace lock.
    public func clean(at directory: URL, dataDirectory: URL? = nil, dryRun: Bool = false) throws -> CleanupReport {
        let repo = try Workspace(at: directory)
        let lock = try openWorkspaceLock(for: repo)
        defer { lock.release() }
        let store = try StateStore(repository: repo, dataDirectory: dataDirectory, agent: agent)
        let plan = try WorkspaceCleanup.Plan(repo: repo, store: store, dryRun: dryRun)
        for url in plan.gitWorktreesToRemove { try repo.removeDisposableWorktree(at: url) }
        return try plan.finishRemovingFiles()
    }

    /// Async variant of `clean(at:dataDirectory:dryRun:)` using non-blocking Git subprocess execution.
    public func cleanAsync(at directory: URL, dataDirectory: URL? = nil, dryRun: Bool = false) async throws -> CleanupReport {
        let repo = try await Workspace.open(at: directory)
        let lock = try openWorkspaceLock(for: repo)
        defer { lock.release() }
        let store = try await StateStore.openAsync(repository: repo, dataDirectory: dataDirectory, agent: agent)
        let plan = try WorkspaceCleanup.Plan(repo: repo, store: store, dryRun: dryRun)
        for url in plan.gitWorktreesToRemove { try await repo.removeDisposableWorktreeAsync(at: url) }
        return try plan.finishRemovingFiles()
    }

    /// Resolve any configured mission and probe every configured harness without executing an iteration.
    public func diagnose(
        at directory: URL, userDirectory: URL? = nil, includeWorkspaceConfig: Bool = true,
        requireTrustedWorkspaceConfig: Bool = false
    ) async throws -> WorkspaceDiagnostics {
        let workspace = try await Workspace.open(at: directory)
        let configuration = try Configuration.load(
            workspace: workspace, agent: agent, userDirectory: userDirectory, includeWorkspaceConfig: includeWorkspaceConfig,
            requireTrustedWorkspaceConfig: requireTrustedWorkspaceConfig)
        try configuration.validate(workspace: workspace)
        let hasMission =
            configuration.mission.prompt != nil || configuration.mission.name != nil
            || !(agent.mission?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) || configuration.tasks.enabled
        let missionWarning: String?
        if hasMission {
            _ = try configuration.resolvedMission(workspace: workspace, agent: agent)
            missionWarning = nil
        } else {
            missionWarning =
                "No mission configured; pass --mission NAME|PATH, --tasks, or --flow NAME|PATH when running, or configure mission in \(agent.executableName).json."
        }
        let workspaceConfigWarnings =
            includeWorkspaceConfig
            ? try Configuration.workspaceConfigRisks(workspace: workspace, agent: agent, userDirectory: userDirectory) : []
        let harnesses = try await Harnesses.selectAll(configuration: configuration, directory: workspace.root)
        let reviewer = try await Harnesses.selectReviewer(configuration: configuration, directory: workspace.root)
        try await reviewer?.detect(in: workspace.root)
        for harness in harnesses { try await harness.detect(in: workspace.root) }
        return WorkspaceDiagnostics(
            configuration: configuration, isGit: workspace.isGit, harnesses: harnesses.map(\.name), reviewer: reviewer?.name,
            missionConfigured: hasMission, missionWarning: missionWarning, workspaceConfigWarnings: workspaceConfigWarnings,
            workspaceRoot: workspace.root)
    }

    /// Execute resolved baseline and verification commands against the workspace for `doctor --check`.
    public func diagnoseChecks(
        at directory: URL, configuration: Configuration
    ) async throws -> (baseline: [DiagnosticCheckResult], verification: [DiagnosticCheckResult]) {
        try configuration.workspace.validate()
        let root = (try? await Workspace.open(at: directory).root) ?? directory
        let runner = CommandRunner()
        let verificationCommands = configuration.verificationCommands(at: root)
        let baselineCommands = configuration.baseline ?? verificationCommands
        return try await ExecutionContext.withRuntimeContext(
            stopFile: ExecutionContext.stopFile, workspace: configuration.workspace, onOutput: ExecutionContext.onOutput
        ) {
            let denyNetwork = ExecutionContext.sandboxMode == .strict || ExecutionContext.sandboxMode == .container
            let scrubEnv = ExecutionContext.sandboxMode == .workspace || ExecutionContext.sandboxMode == .strict
            func runAll(_ commands: [String]) async throws -> [DiagnosticCheckResult] {
                var results: [DiagnosticCheckResult] = []
                for command in commands {
                    let wrapped = try Sandbox.wrap(
                        executable: "/bin/sh", arguments: ["-c", command], mode: ExecutionContext.sandboxMode, workspace: root,
                        denyNetwork: denyNetwork)
                    let result = try await runner.runAsync(
                        wrapped.executable, wrapped.arguments, cwd: root, timeout: configuration.limits.timeoutSeconds,
                        scrubSensitiveEnvironment: scrubEnv)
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
}
