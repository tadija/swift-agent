import Foundation
import Synchronization

struct RunObserver {
    let onEvent: (ExecutionEvent) -> Void
    let onProgress: (String) -> Void
    func emit(_ type: ExecutionEvent.Kind, record: Record, outcome: String? = nil) {
        onEvent(
            ExecutionEvent(
                type: type, sessionID: record.sessionID, workspace: record.repository, record: record, outcome: outcome))
    }
}

public final class Runner: Sendable {
    func beginPhase(
        _ phase: String, detail: String? = nil, record: inout Record, started: inout TimeInterval, store: StateStore,
        observer: RunObserver
    ) throws {
        record.finishPhase(started: started)
        record.phase = phase
        started = ProcessInfo.processInfo.systemUptime
        try store.save(record)
        observer.onProgress(detail.map { "\(phase) [\($0)]…" } ?? "\(phase)…")
        observer.emit(.phaseStarted, record: record)
        switch phase {
        case "Harness": observer.emit(.harnessStarted, record: record)
        case "Verification": observer.emit(.verificationStarted, record: record)
        case "Independent review": observer.emit(.reviewStarted, record: record)
        default: break
        }
    }

    private let commands = CommandRunner()
    private let pullRequestsState = Mutex(PullRequests())
    var pullRequests: PullRequests {
        get { pullRequestsState.withLock { $0 } }
        set { pullRequestsState.withLock { $0 = newValue } }
    }
    public var pullRequestProvider: (any PullRequestProvider)? {
        get { pullRequestsState.withLock { $0.provider } }
        set { pullRequestsState.withLock { $0.provider = newValue } }
    }
    public let agent: AgentDefinition
    public init(agent: AgentDefinition = .generic) { self.agent = agent }

    private func configuredTargetBranch(for configuration: Configuration) -> String? {
        if let branch = configuration.git.branch { return branch }
        if configuration.workspace.delivery != .local, let branch = agent.gitBranch { return branch }
        return nil
    }

    private func preparePromptConfiguration(
        _ configuration: Configuration?, repository: Workspace
    ) throws -> (configuration: Configuration, mission: Mission) {
        var config = try configuration ?? Configuration.load(workspace: repository, agent: agent)
        let resolvedMission = try config.resolvedMission(workspace: repository, agent: agent)
        config.mission.completionCriteria = resolvedMission.completionCriteria
        if let missionMode = resolvedMission.mode, config.workspace.mode == .standard { config.workspace.mode = missionMode }
        return (config, resolvedMission)
    }

    private func renderPrompt(
        configuration: Configuration, mission: Mission, branch: String, store: StateStore
    ) throws -> String {
        let recent = try store.recent(branch: branch)
        return Planner.prompt(
            mission: mission.markdown, instructions: configuration.instructions, recent: recent, configuration: configuration,
            templates: agent.templates)
    }

    public func prompt(at directory: URL, configuration: Configuration? = nil, dataDirectory: URL? = nil) throws -> String {
        let repo = try Workspace(at: directory)
        let store = try StateStore(repository: repo, dataDirectory: dataDirectory, agent: agent)
        let prepared = try preparePromptConfiguration(configuration, repository: repo)
        let branch = try configuredTargetBranch(for: prepared.configuration) ?? repo.currentBranch()
        return try renderPrompt(configuration: prepared.configuration, mission: prepared.mission, branch: branch, store: store)
    }

    public func promptAsync(
        at directory: URL, configuration: Configuration? = nil, dataDirectory: URL? = nil
    ) async throws -> String {
        let repo = try await Workspace.open(at: directory)
        let store = try await StateStore.openAsync(repository: repo, dataDirectory: dataDirectory, agent: agent)
        let prepared = try preparePromptConfiguration(configuration, repository: repo)
        let branch = try await targetBranchAsync(configuration: prepared.configuration, repository: repo)
        return try renderPrompt(configuration: prepared.configuration, mission: prepared.mission, branch: branch, store: store)
    }

    private func targetBranchAsync(configuration: Configuration, repository: Workspace) async throws -> String {
        if let branch = configuredTargetBranch(for: configuration) { return branch }
        return try await repository.currentBranchAsync()
    }

    private func resolve(_ configuration: Configuration, repository: Workspace) async throws -> Configuration {
        var configuration = configuration
        if configuration.workspace.mode == .io {
            if configuration.modes.io.inputDir == "input" {
                configuration.modes.io.inputDir = try WorkspaceFiles.conventionalDirectory("input", in: repository.root)
                    .lastPathComponent
            }
            if configuration.modes.io.outputDir == "output" {
                configuration.modes.io.outputDir = try WorkspaceFiles.conventionalDirectory("output", in: repository.root)
                    .lastPathComponent
            }
            try configuration.validate()
        }
        if configuration.workspace.delivery == .git && [.pr, .squash].contains(configuration.git.action) {
            let base: String
            if let configuredBase = configuration.git.base {
                base = configuredBase
            } else {
                base = try await repository.currentBranchAsync()
            }
            _ = try await repository.gitAsync(["check-ref-format", "--branch", base])
            configuration.git.base = base
            if configuration.git.branch == nil {
                // Use a sibling name to avoid collisions with an existing default branch.
                let prefix = (agent.gitBranch ?? agent.executableName).replacingOccurrences(of: "/", with: "-")
                let tag = configuration.git.action == .squash ? "squash" : "change"
                configuration.git.branch = "\(prefix)-\(tag)-\(UUID().uuidString.lowercased().prefix(8))"
            }
            guard configuration.git.branch != base else {
                let kind = configuration.git.action == .squash ? "squash" : "PR"
                throw AgentError.message("A \(kind) topic branch must differ from its base")
            }
            if configuration.git.action == .pr {
                try await pullRequests.check(
                    repository: repository, forge: configuration.git.forge, timeout: configuration.limits.timeoutSeconds)
            }
        } else {
            configuration.git.branch = try await targetBranchAsync(configuration: configuration, repository: repository)
        }
        return configuration
    }

    public func execute(
        _ request: RunRequest, harnesses: [any HarnessAdapter]? = nil, reviewer: (any HarnessAdapter)? = nil,
        onEvent: @escaping (ExecutionEvent) -> Void = { _ in }, onHarnessesSelected: ([String]) -> Void = { _ in },
        onProgress: @escaping (String) -> Void = { _ in }, onOutput: (@Sendable (String) -> Void)? = nil,
        onIteration: (Record) -> Void = { _ in }
    ) async throws -> RunResult {
        try await executeInternal(
            request, harnesses: harnesses, reviewer: reviewer, missionOverride: nil, onEvent: onEvent,
            onHarnessesSelected: onHarnessesSelected, onProgress: onProgress, onOutput: onOutput, onIteration: onIteration)
    }

    func executeInternal(
        _ request: RunRequest, harnesses: [any HarnessAdapter]? = nil, reviewer: (any HarnessAdapter)? = nil,
        missionOverride: Mission? = nil, acquireLock: Bool = true, existingStore: StateStore? = nil,
        existingStopFile: URL? = nil, onEvent: @escaping (ExecutionEvent) -> Void = { _ in },
        onHarnessesSelected: ([String]) -> Void = { _ in }, onProgress: @escaping (String) -> Void = { _ in },
        onOutput: (@Sendable (String) -> Void)? = nil, onIteration: (Record) -> Void = { _ in }
    ) async throws -> RunResult {
        let repo = try await Workspace.open(at: request.directory)
        var configuration = try request.configuration ?? Configuration.load(workspace: repo, agent: agent)
        try configuration.validate(workspace: repo)
        let branchWasExplicit = configuration.git.branch != nil
        configuration.workspace.protectedPaths.append(agent.executableName + ".json")
        let resolvedMission = try missionOverride ?? configuration.resolvedMission(workspace: repo, agent: agent)
        let mission = resolvedMission.markdown
        configuration.mission.completionCriteria = resolvedMission.completionCriteria
        if let missionMode = resolvedMission.mode, configuration.workspace.mode == .standard {
            configuration.workspace.mode = missionMode
            try configuration.validate(workspace: repo)
        }
        let selectedHarnesses: [any HarnessAdapter]
        if let provided = harnesses {
            selectedHarnesses = provided
        } else {
            selectedHarnesses = try await Harnesses.selectAll(
                configuration: configuration, directory: repo.root, yolo: request.yolo)
        }
        let harnesses = selectedHarnesses
        guard !harnesses.isEmpty else { throw AgentError.message("At least one harness is required") }
        onHarnessesSelected(harnesses.map(\.name))
        let deadline = request.deadline
        let force = request.force
        let skipChecks = request.skipChecks
        let dataDirectory = request.dataDirectory
        let sessionLock =
            acquireLock
            ? try RepositoryLock(at: repo.commonDirectory.appendingPathComponent(agent.executableName + ".lock")) : nil
        defer { sessionLock?.release() }
        let store: StateStore
        if let existingStore {
            store = existingStore
        } else {
            store = try await StateStore.openAsync(repository: repo, dataDirectory: dataDirectory, agent: agent)
        }
        let ownsStopFile = existingStopFile == nil
        let stop = existingStopFile ?? repo.commonDirectory.appendingPathComponent(agent.executableName + ".stop")
        if ownsStopFile { try? FileManager.default.removeItem(at: stop) }
        defer { if ownsStopFile { try? FileManager.default.removeItem(at: stop) } }
        return try await ExecutionContext.withRuntimeContext(
            stopFile: stop, workspace: configuration.workspace, onOutput: onOutput
        ) {
            let observer = RunObserver(onEvent: onEvent, onProgress: onProgress)
            configuration = try await resolve(configuration, repository: repo)
            for harness in harnesses { try await harness.detect(in: repo.root) }
            let resolvedReviewer: (any HarnessAdapter)?
            if let reviewer {
                resolvedReviewer = reviewer
            } else {
                resolvedReviewer = try await Harnesses.selectReviewer(configuration: configuration, directory: repo.root)
            }
            try await resolvedReviewer?.detect(in: repo.root)
            let sessionID = UUID().uuidString.lowercased()
            onEvent(ExecutionEvent(type: .runStarted, sessionID: sessionID, workspace: repo.root.path))
            var stopReason = RunStopReason.iterationLimit
            var runOutcome = "run_failed"
            defer {
                onEvent(
                    ExecutionEvent(type: .runFinished, sessionID: sessionID, workspace: repo.root.path, outcome: runOutcome))
            }
            let queue =
                try configuration.workspace.mode == .tasks
                ? TaskQueue(
                    workspace: repo, path: configuration.modes.tasks.tasksDir,
                    reports: configuration.modes.tasks.generateReports, templates: agent.templates) : nil
            defer { queue?.lock.release() }
            if let queue {
                configuration.modes.tasks.tasksDir = String(queue.root.path.dropFirst(repo.root.path.count + 1))
                let literal = configuration.modes.tasks.tasksDir.map { "\\*?[]".contains($0) ? "\\" + String($0) : String($0) }
                    .joined()
                configuration.workspace.protectedPaths += [literal, literal + "/*"]
            }
            var activeTask: (url: URL, text: String, resumed: Bool)?
            var records: [Record] = []
            var archivedFiles: [String] = []
            var failures = 0
            var empty = 0
            var totalTokens = 0
            for index in 0..<configuration.limits.maxIterations {
                if ExecutionContext.isCancellationRequested {
                    runOutcome = "cancelled"
                    stopReason = .cancelled
                    break
                }
                if deadline.map({ Date() >= $0 }) == true {
                    runOutcome = "window_ended"
                    stopReason = .deadline
                    break
                }
                runOutcome = "run_failed"
                if let queue, activeTask == nil {
                    guard let selected = try queue.next() else {
                        try queue.summary()
                        runOutcome = "tasks_empty"
                        stopReason = .queueEmpty
                        break
                    }
                    activeTask = selected
                    onEvent(
                        ExecutionEvent(
                            type: selected.resumed ? .taskResumed : .taskClaimed, sessionID: sessionID,
                            workspace: repo.root.path,
                            taskPath: configuration.modes.tasks.tasksDir + "/wip/" + selected.url.lastPathComponent))
                }
                var iterationConfig = configuration
                var iterationMission = mission
                if let activeTask {
                    iterationConfig.mission.completionCriteria =
                        "The active task is fully fulfilled, with its requested results verified. "
                        + (configuration.mission.completionCriteria ?? "")
                    iterationMission = agent.templates.renderKnown(
                        "tasks.assignment", values: ["mission": mission, "assignment": activeTask.text])
                }
                let budget = min(configuration.limits.timeoutSeconds, deadline?.timeIntervalSinceNow ?? .infinity)
                let harness = harnesses[index % harnesses.count]
                onProgress("Iteration \(index + 1) of \(configuration.limits.maxIterations) [\(harness.name)]")
                var record = try await iteration(
                    repo: repo, config: iterationConfig, harness: harness, reviewer: resolvedReviewer, store: store,
                    sessionID: sessionID, mission: iterationMission,
                    taskPath: activeTask.map { configuration.modes.tasks.tasksDir + "/wip/" + $0.url.lastPathComponent },
                    deadline: ProcessInfo.processInfo.systemUptime + budget, force: force, branchWasExplicit: branchWasExplicit,
                    skipChecks: skipChecks, observer: observer)
                if let queue, let task = activeTask, record.outcome == .completed, !record.terminal {
                    do {
                        try queue.complete(task.url, expected: task.text)
                        onEvent(
                            ExecutionEvent(
                                type: .taskCompleted, sessionID: sessionID, workspace: repo.root.path, record: record,
                                taskPath: configuration.modes.tasks.tasksDir + "/done/" + task.url.lastPathComponent))
                        activeTask = nil
                    } catch {
                        record.outcome = .taskTransitionFailed
                        record.terminal = true
                        record.detail = String(describing: error)
                        try store.save(record)
                    }
                }
                if configuration.modes.tasks.generateReports, let queue,
                    let task = activeTask?.url ?? record.taskPath.map({ repo.root.appendingPathComponent($0) })
                {
                    let summary = Planner.summary(from: record.task ?? "", prefix: agent.executableName)
                    var priorForTask: [Record] = []
                    for item in (try? store.history()) ?? [] where item.taskPath == record.taskPath && item.id != record.id {
                        if item.outcome == .completed { break }
                        priorForTask.append(item)
                    }
                    var byID: [String: Record] = [:]
                    for item in priorForTask + records + [record] where item.taskPath == record.taskPath {
                        byID[item.id] = item
                    }
                    let taskRecords = byID.values.sorted {
                        if $0.id == record.id { return false }
                        if $1.id == record.id { return true }
                        return $0.started < $1.started
                    }
                    let message: String
                    if let lastCommit = taskRecords.compactMap(\.commit).last {
                        message = try await repo.gitAsync(["log", "-1", "--format=%B", lastCommit])
                    } else {
                        message = agent.executableName + ": " + summary
                    }
                    try queue.report(task: task, records: taskRecords, message: message)
                }
                records.append(record)
                archivedFiles.append(contentsOf: record.archivedFiles)
                if let maxRecords = configuration.limits.maxHistoryRecords { _ = try? store.prune(keeping: maxRecords) }
                observer.emit(.iterationFinished, record: record)
                if !record.succeeded || record.terminal { observer.emit(.failure, record: record) }
                runOutcome = record.terminal ? "run_failed" : record.outcome.rawValue
                onIteration(record)
                failures = record.succeeded ? 0 : failures + 1
                empty = record.succeeded && record.paths.isEmpty && record.outcome != .completed ? empty + 1 : 0
                if let usage = record.usage { totalTokens += usage.inputTokens + usage.outputTokens }
                if record.outcome == .cancelled {
                    stopReason = .cancelled
                } else if record.outcome == .timedOut {
                    stopReason = .timedOut
                } else if record.terminal {
                    stopReason = .terminalFailure
                } else if record.outcome == .completed, queue == nil {
                    stopReason = .missionCompleted
                } else if let maxTokens = configuration.limits.maxTokens, totalTokens >= maxTokens {
                    stopReason = .tokenBudget
                } else if failures >= configuration.limits.failureLimit {
                    stopReason = .failureLimit
                } else if empty >= configuration.limits.saturationLimit {
                    stopReason = .saturationLimit
                } else {
                    continue
                }
                break
            }
            var squashCommit: String?
            if configuration.workspace.delivery == .git && configuration.git.action == .squash,
                stopReason == .missionCompleted || (stopReason == .queueEmpty && !records.isEmpty),
                let sourceBranch = configuration.git.branch, let targetBranch = configuration.git.base,
                let sourceSHA = await repo.refAsync("refs/heads/" + sourceBranch),
                let targetSHA = await repo.refAsync("refs/heads/" + targetBranch),
                (try? await repo.gitAsync(["rev-parse", sourceSHA + "^{tree}"]))
                    != (try? await repo.gitAsync(["rev-parse", targetSHA + "^{tree}"]))
            {
                let squashBudget = min(configuration.limits.timeoutSeconds, deadline?.timeIntervalSinceNow ?? .infinity)
                let squashResult = try await squashLocked(
                    repo: repo, configuration: configuration, sourceBranch: sourceBranch, targetBranch: targetBranch,
                    harness: harnesses.first, useHarness: true, deleteBranch: false, store: store,
                    deadline: ProcessInfo.processInfo.systemUptime + max(30, squashBudget), onProgress: onProgress)
                squashCommit = squashResult.commit
                onProgress("Squashed \(sourceBranch) into \(targetBranch) (\(squashResult.commit.prefix(12)))")
                onEvent(
                    ExecutionEvent(
                        type: .squashed, sessionID: sessionID, workspace: repo.root.path, record: records.last,
                        outcome: "squashed"))
            }
            return RunResult(
                sessionID: sessionID, records: records, stopReason: stopReason, squashCommit: squashCommit,
                archivedFiles: archivedFiles)
        }
    }

    public func run(
        at directory: URL, configuration: Configuration? = nil, harness: (any HarnessAdapter)? = nil, dataDirectory: URL? = nil,
        force: Bool = false, skipChecks: Bool = false, reviewer: (any HarnessAdapter)? = nil,
        onEvent: @escaping (ExecutionEvent) -> Void = { _ in }, onProgress: @escaping (String) -> Void = { _ in }
    ) async throws -> Record {
        let repo = try await Workspace.open(at: directory)
        var config = try configuration ?? Configuration.load(workspace: repo, agent: agent)
        config.limits.maxIterations = 1
        guard
            let record = try await execute(
                RunRequest(
                    directory: directory, configuration: config, dataDirectory: dataDirectory, force: force,
                    skipChecks: skipChecks), harnesses: harness.map { [$0] }, reviewer: reviewer, onEvent: onEvent,
                onProgress: { message in if !message.hasPrefix("Iteration 1 of 1") { onProgress(message) } }
            ).records.first
        else { throw AgentError.message("No iteration started (cancelled or no tasks remain)") }
        return record
    }

    func reconcileInterruptedIfNeeded(repo: Workspace, store: StateStore) async throws {
        guard let previous = try store.latest, previous.outcome == .running else { return }
        var recovered = previous
        if repo.isGit, let commit = previous.commit, await repo.refAsync("refs/heads/" + previous.branch) == commit {
            recovered.outcome = .committed
            try store.own(branch: previous.branch, commit: commit)
        } else {
            recovered.outcome = .interrupted
        }
        recovered.phase = nil
        recovered.finished = Date()
        recovered.detail =
            repo.isGit
            ? "Recovered after interruption. Inspect abandoned worktrees at " + store.directory.path
            : "Recovered after interruption. Ordinary workspace edits may remain; inspect the workspace before continuing."
        try store.save(recovered)
    }

    func invokeHarness(
        _ harness: any HarnessAdapter, mission: String, config: Configuration, recent: [Record], workspace: URL,
        store: StateStore, sourceRoot: URL? = nil, deadline: TimeInterval, record: inout Record, observer: RunObserver,
        ioRejectionOnError: Bool = false
    ) async throws -> CommandResult {
        let response: CommandResult
        do {
            response = try await executeHarness(
                harness, mission: mission, config: config, recent: recent, workspace: workspace, staging: store.directory,
                sourceRoot: sourceRoot, timeout: try ExecutionContext.remaining(until: deadline))
        } catch {
            if case AgentError.cancelled = error {
                record.outcome = .cancelled
            } else if case AgentError.timedOut = error {
                record.outcome = .timedOut
            } else if ExecutionContext.isCancellationRequested {
                record.outcome = .cancelled
            } else {
                record.outcome = ioRejectionOnError ? .rejected : .harnessFailed
            }
            throw error
        }
        record.usage = response.usage
        let logContent = response.transcript ?? response.output
        if !logContent.isEmpty, let logURL = store.saveLog(logContent, for: record.id) { record.logPath = logURL.path }
        observer.emit(.harnessFinished, record: record)
        record.task = String((response.stdout.isEmpty ? response.output : response.stdout).suffix(8192))
        return response
    }

    func finalizeCompletion(output: String, configuration: Configuration, record: inout Record, observer: RunObserver) {
        if Planner.claimsCompletion(output, configuration: configuration) {
            record.outcome = .completed
            observer.emit(.missionCompleted, record: record)
        }
    }

    func recordFailure(_ error: Error, on record: inout Record) {
        if record.outcome == .running {
            switch error {
            case AgentError.cancelled: record.outcome = .cancelled
            case AgentError.timedOut: record.outcome = .timedOut
            default: record.outcome = .rejected
            }
        }
        if [.committed, .pushed, .prOpened, .changed].contains(record.outcome) { record.terminal = true }
        record.detail = String(describing: error)
    }

    func finishIteration(_ record: inout Record, phaseStarted: TimeInterval, store: StateStore) throws {
        record.finishPhase(started: phaseStarted)
        record.phase = nil
        record.finished = Date()
        try store.save(record)
    }

    private func iteration(
        repo: Workspace, config: Configuration, harness: any HarnessAdapter, reviewer: (any HarnessAdapter)?, store: StateStore,
        sessionID: String, mission: String, taskPath: String?, deadline: TimeInterval, force: Bool, branchWasExplicit: Bool,
        skipChecks: Bool, observer: RunObserver
    ) async throws -> Record {
        try await reconcileInterruptedIfNeeded(repo: repo, store: store)
        let backend: any IterationBackend
        if repo.isGit {
            let branch = try await targetBranchAsync(configuration: config, repository: repo)
            backend = try await GitIterationBackend(
                repo: repo, config: config, agent: agent, harnessName: harness.name, store: store, sessionID: sessionID,
                taskPath: taskPath, force: force, branchWasExplicit: branchWasExplicit, observer: observer, commands: commands,
                pullRequests: pullRequests, targetBranch: branch)
        } else {
            backend = try DirectIterationBackend(
                repo: repo, config: config, harnessName: harness.name, store: store, sessionID: sessionID, taskPath: taskPath)
        }
        return try await executeIteration(
            repo: repo, backend: backend, config: config, harness: harness, reviewer: reviewer, store: store, mission: mission,
            deadline: deadline, skipChecks: skipChecks, observer: observer)
    }

    private func executeIteration(
        repo: Workspace, backend: any IterationBackend, config: Configuration, harness: any HarnessAdapter,
        reviewer: (any HarnessAdapter)?, store: StateStore, mission: String, deadline: TimeInterval, skipChecks: Bool,
        observer: RunObserver
    ) async throws -> Record {
        let recent = backend.recent
        observer.emit(.iterationStarted, record: backend.record)
        try store.save(backend.record)
        var phaseStarted = ProcessInfo.processInfo.systemUptime
        func beginPhase(_ phase: String, detail: String? = nil) throws {
            try self.beginPhase(
                phase, detail: detail, record: &backend.record, started: &phaseStarted, store: store, observer: observer)
        }
        func remaining() throws -> TimeInterval { try ExecutionContext.remaining(until: deadline) }
        func checks(_ values: [String], at directory: URL, baseline: Bool) async throws {
            try await executeChecks(
                values, at: directory, baseline: baseline, record: &backend.record, store: store, deadline: deadline,
                observer: observer, configuration: config, sourceRoot: backend.checkSourceRoot)
        }

        do {
            _ = try remaining()
            try beginPhase("Setup")
            try await backend.setup()
            let resolvedVerification = config.verificationCommands(at: backend.harnessWorkspace)
            let verification = skipChecks ? [] : resolvedVerification
            let baselineCommands = skipChecks ? [] : (config.baseline ?? resolvedVerification)
            if baselineCommands.isEmpty && backend.skipsEmptyCheckPhases {
                observer.onProgress(skipChecks ? "Baseline skipped (--skip-checks)" : "Baseline skipped (empty command list)")
            } else {
                try beginPhase("Baseline")
                try await checks(baselineCommands, at: backend.harnessWorkspace, baseline: true)
            }
            try await backend.assertBaselineUnchanged()
            _ = try remaining()
            try beginPhase("Harness", detail: harness.name)
            let response = try await invokeHarness(
                harness, mission: mission, config: config, recent: recent, workspace: backend.harnessWorkspace, store: store,
                sourceRoot: backend.harnessSourceRoot, deadline: deadline, record: &backend.record, observer: observer,
                ioRejectionOnError: backend.ioRejectionOnError)
            if backend.hasReviewCollectionPhase { try beginPhase("Review") }
            _ = try remaining()
            if response.timedOut { throw AgentError.timedOut }
            guard response.status == 0 else {
                backend.record.outcome = .harnessFailed
                throw AgentError.message("Harness exited \(response.status): \(response.output.suffix(2000))")
            }
            let candidate = try await backend.collectAndValidateCandidate(
                claimingCompletion: Planner.claimsCompletion(response.stdout, configuration: config)
            ) { paths, worktree, baseline in
                try await PatchGuard.validateGitCandidate(
                    paths: paths, repository: repo, worktree: worktree, baseline: baseline,
                    limit: config.limits.maxChangedFiles, protectedPaths: config.workspace.protectedPaths,
                    maxPatchBytes: config.limits.maxPatchBytes, allowBinary: config.workspace.mode == .io,
                    strictVerificationGuard: config.limits.strictVerificationGuard,
                    secretAllowlist: config.workspace.secretAllowlist)
            }
            backend.record.paths = candidate.paths
            if candidate.hasCandidate {
                _ = try remaining()
                if verification.isEmpty && backend.skipsEmptyCheckPhases {
                    observer.onProgress(
                        skipChecks ? "Verification skipped (--skip-checks)" : "Verification skipped (empty command list)")
                } else {
                    try beginPhase("Verification")
                }
                let verificationDirectory = try await backend.prepareVerificationWorkspace()
                try await checks(verification, at: verificationDirectory, baseline: false)
                observer.emit(.verificationFinished, record: backend.record)
                try await backend.assertVerificationUnchanged(
                    at: verificationDirectory, checksPassed: backend.record.checks.allSatisfy { $0.status == 0 })
                if let reviewer {
                    try beginPhase("Independent review", detail: reviewer.name)
                    let changes = try await backend.reviewChanges(at: verificationDirectory)
                    try await review(
                        reviewer, record: &backend.record,
                        mission: mission + "\n" + Planner.completionContext(config, templates: agent.templates),
                        workspace: verificationDirectory, staging: store.directory, configuration: config,
                        sourceRoot: backend.checkSourceRoot, changes: changes, deadline: deadline, observer: observer)
                    try await backend.assertReviewUnchanged(verificationDirectory: verificationDirectory)
                }
                _ = try remaining()
            }
            try await backend.publish(response: response, hasCandidate: candidate.hasCandidate, deadline: deadline) {
                try beginPhase("Publication")
            }
            observer.emit(.deliveryFinished, record: backend.record)
            finalizeCompletion(output: response.stdout, configuration: config, record: &backend.record, observer: observer)
        } catch { recordFailure(error, on: &backend.record) }
        if backend.hasCleanupPhase {
            // Cleanup must still run if persisting its phase fails.
            try? beginPhase("Cleanup")
        }
        await backend.cleanup()
        try finishIteration(&backend.record, phaseStarted: phaseStarted, store: store)
        return backend.record
    }
}
