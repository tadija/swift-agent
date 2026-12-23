import Foundation

/// Validated flow run context produced by `FlowCheckpointLoader` before executing stages.
struct PreparedFlowRun: Sendable {
    let configuration: Configuration
    let finalAction: FlowFinalAction
    let sharedBranch: String?
    let sharedBase: String?
    let checkpoint: FlowCheckpoint
    let archivedFiles: [String]
}

/// Loads and validates either a resumed `FlowCheckpoint` or a fresh flow execution plan.
struct FlowCheckpointLoader: Sendable {
    let agent: AgentDefinition
    let pullRequests: PullRequests

    func load(request: FlowRunRequest, repository: Workspace, store: StateStore) async throws -> PreparedFlowRun {
        let baseConfig = try request.configuration ?? Configuration.load(workspace: repository, agent: agent)
        if request.resume {
            return try await resume(request: request, baseConfig: baseConfig, repository: repository, store: store)
        }
        return try await startFresh(request: request, baseConfig: baseConfig, repository: repository)
    }

    private func resume(
        request: FlowRunRequest, baseConfig: Configuration, repository: Workspace, store: StateStore
    ) async throws -> PreparedFlowRun {
        guard var saved = try store.flowCheckpoint else {
            throw AgentError.message("No flow checkpoint found to resume for '\(request.flow.name)'")
        }
        guard saved.flowName == request.flow.name else {
            throw AgentError.message(
                "Saved flow checkpoint is for '\(saved.flowName)', not '\(request.flow.name)'. Resume '\(saved.flowName)' or start '\(request.flow.name)' without --resume."
            )
        }
        guard saved.status != .completed else {
            throw AgentError.message("Flow '\(request.flow.name)' already completed; run without --resume to start a new run")
        }
        guard saved.stages.map(\.name) == request.flow.stages.map(\.name) else {
            throw AgentError.message(
                "Flow '\(request.flow.name)' stages changed since checkpoint was saved; run without --resume to start a fresh run"
            )
        }

        let finalAction = request.finalActionOverride ?? saved.finalAction
        if finalAction != .none && !repository.isGit {
            throw AgentError.message("Flow final action '\(finalAction.rawValue)' requires a Git repository")
        }
        if finalAction != .none && saved.delivery != .git {
            throw AgentError.message(
                "Cannot apply Git final action '\(finalAction.rawValue)' when resuming a local-delivery flow")
        }

        var config = baseConfig
        config.workspace.delivery = saved.delivery
        let sharedBranch: String?
        if let savedBranch = saved.branch {
            if let requestedBranch = config.git.branch, requestedBranch != savedBranch {
                throw AgentError.message(
                    "Flow checkpoint uses branch '\(savedBranch)', which conflicts with requested branch '\(requestedBranch)'")
            }
            sharedBranch = savedBranch
        } else {
            sharedBranch = config.git.branch
        }
        let sharedBase: String?
        if let savedBase = saved.base {
            if let requestedBase = config.git.base, requestedBase != savedBase {
                throw AgentError.message(
                    "Flow checkpoint uses base '\(savedBase)', which conflicts with requested base '\(requestedBase)'")
            }
            sharedBase = savedBase
        } else {
            sharedBase = config.git.base
        }

        let resolved: ResolvedGitBranches
        if config.workspace.delivery == .git && repository.isGit {
            resolved = try await GitDelivery.resolveBranches(
                configuredBranch: sharedBranch, configuredBase: sharedBase, delivery: config.workspace.delivery,
                requiresDistinctBase: [.squash, .pr].contains(finalAction), requiresPullRequestCheck: finalAction == .pr,
                generatedBranchTag: nil, fallbackToTargetBranch: false,
                distinctBranchError: { branch, base in "Flow working branch (\(branch ?? "")) must differ from base (\(base))"
                }, repository: repository, agent: agent, forge: config.git.forge, remote: config.git.remote,
                timeout: config.limits.timeoutSeconds, pullRequests: pullRequests)
        } else {
            resolved = ResolvedGitBranches(branch: sharedBranch, base: sharedBase)
        }

        config.git.branch = resolved.branch
        config.git.base = resolved.base
        try config.validate(workspace: repository)

        saved.finalAction = finalAction
        saved.status = .running
        saved.detail = nil
        saved.finished = nil
        saved.updated = Date()
        return PreparedFlowRun(
            configuration: config, finalAction: finalAction, sharedBranch: resolved.branch, sharedBase: resolved.base,
            checkpoint: saved, archivedFiles: saved.archivedFiles)
    }

    private func startFresh(
        request: FlowRunRequest, baseConfig: Configuration, repository: Workspace
    ) async throws -> PreparedFlowRun {
        var config = baseConfig
        if let flowDelivery = request.flow.delivery, request.configuration == nil { config.workspace.delivery = flowDelivery }
        let finalAction = request.finalActionOverride ?? request.flow.onComplete
        if finalAction != .none && repository.isGit { config.workspace.delivery = .git }
        if finalAction != .none && !repository.isGit {
            throw AgentError.message("Flow final action '\(finalAction.rawValue)' requires a Git repository")
        }

        // Resolve shared working branch & base branch up front so all stages commit to one branch.
        let resolved: ResolvedGitBranches
        if config.workspace.delivery == .git && repository.isGit {
            resolved = try await GitDelivery.resolveBranches(
                configuredBranch: config.git.branch, configuredBase: config.git.base, delivery: config.workspace.delivery,
                requiresDistinctBase: [.squash, .pr].contains(finalAction), requiresPullRequestCheck: finalAction == .pr,
                generatedBranchTag: AuditArchive.sanitizedBranch(request.flow.name), fallbackToTargetBranch: true,
                distinctBranchError: { branch, base in "Flow working branch (\(branch ?? "")) must differ from base (\(base))"
                }, repository: repository, agent: agent, forge: config.git.forge, remote: config.git.remote,
                timeout: config.limits.timeoutSeconds, pullRequests: pullRequests)
        } else {
            resolved = ResolvedGitBranches(branch: config.git.branch, base: config.git.base)
        }
        config.git.branch = resolved.branch
        config.git.base = resolved.base
        try config.validate(workspace: repository)

        let startStageIndex: Int
        if let stage = request.stage {
            guard let idx = request.flow.stages.firstIndex(where: { $0.name == stage }) else {
                let available = request.flow.stages.map(\.name).joined(separator: ", ")
                throw AgentError.message(
                    "Unknown stage '\(stage)' in flow '\(request.flow.name)'. Available stages: \(available)")
            }
            startStageIndex = idx
        } else {
            startStageIndex = 0
        }

        let now = Date()
        let stageCheckpoints = request.flow.stages.enumerated().map { index, stage in
            FlowStageCheckpoint(name: stage.name, status: index < startStageIndex ? .completed : .pending)
        }
        let checkpoint = FlowCheckpoint(
            id: UUID().uuidString.lowercased(), flowName: request.flow.name, sourcePath: request.flow.sourcePath,
            delivery: config.workspace.delivery, finalAction: finalAction, branch: resolved.branch, base: resolved.base,
            status: .running, stages: stageCheckpoints, started: now, updated: now)
        return PreparedFlowRun(
            configuration: config, finalAction: finalAction, sharedBranch: resolved.branch, sharedBase: resolved.base,
            checkpoint: checkpoint, archivedFiles: [])
    }
}

/// Prepared execution inputs for a single stage inside a `Flow`.
struct FlowStagePlan: Sendable {
    let effectiveStage: FlowStage
    let runRequest: RunRequest
    let missionOverride: Mission?
}

/// Executes flow stages sequentially while maintaining stage checkpoint state.
struct FlowStageRunner: Sendable {
    let runner: Runner

    static func stagePlan(for stage: FlowStage, index: Int, request: FlowRunRequest, baseConfig: Configuration) -> FlowStagePlan
    {
        let effectiveMaxIterations = Flows.effectiveMaxIterations(
            for: stage, override: baseConfig.limits.maxFlowStageIterations)
        var effectiveStage = stage
        effectiveStage.maxIterations = effectiveMaxIterations

        var stageConfig = baseConfig
        stageConfig.limits.maxIterations = effectiveMaxIterations
        if baseConfig.workspace.delivery == .git { stageConfig.git.action = .commit }
        if let mode = stage.mode { stageConfig.workspace.mode = mode }
        stageConfig.tasks.enabled = stage.tasks
        if let stageHarness = stage.harness { stageConfig.executor = stageHarness }
        if let stageReviewer = stage.reviewer { stageConfig.reviewer = stageReviewer }
        if let stageInstructions = stage.instructions {
            if stageConfig.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                stageConfig.instructions = stageInstructions
            } else {
                stageConfig.instructions += "\n\n" + stageInstructions
            }
        }

        let missionOverride: Mission?
        if let inlinePrompt = stage.prompt {
            stageConfig.mission.name = nil
            stageConfig.mission.prompt = nil
            stageConfig.mission.completion = stage.completion
            missionOverride = Mission(
                name: "\(request.flow.name):\(stage.name)", summary: stage.name, markdown: inlinePrompt,
                completion: stage.completion, origin: request.flow.origin, sourcePath: request.flow.sourcePath, mode: stage.mode
            )
        } else {
            if let stageMission = stage.mission {
                stageConfig.mission.name = stageMission
                stageConfig.mission.prompt = nil
            }
            if let criteria = stage.completion { stageConfig.mission.completion = criteria }
            missionOverride = nil
        }

        let runRequest = RunRequest(
            directory: request.directory, configuration: stageConfig, dataDirectory: request.dataDirectory,
            deadline: request.deadline, force: request.force || index > 0 || request.resume || request.stage != nil,
            skipChecks: request.skipChecks || (stage.skipChecks ?? false), yolo: request.yolo, verbose: request.verbose)
        return FlowStagePlan(effectiveStage: effectiveStage, runRequest: runRequest, missionOverride: missionOverride)
    }

    static func stageSucceeded(_ stage: FlowStage, result: RunResult) -> Bool {
        switch result.stopReason {
        case .missionCompleted, .queueEmpty: return true
        case .iterationLimit, .saturationLimit: return stage.allowIncomplete && (result.records.last?.succeeded ?? true)
        default: return false
        }
    }

    func runStages(
        request: FlowRunRequest, baseConfig: Configuration, store: StateStore, stopFile: URL, checkpoint: inout FlowCheckpoint,
        archivedFiles: inout [String], harnesses: [any HarnessAdapter]?, reviewer: (any HarnessAdapter)?,
        onEvent: @escaping (ExecutionEvent) -> Void, onStageStart: (FlowStage, Int, Int) -> Void,
        onProgress: @escaping (String) -> Void, onOutput: (@Sendable (String) -> Void)?, onIteration: (Record) -> Void
    ) async throws -> (results: [FlowStageResult], allSucceeded: Bool) {
        var stageResults: [FlowStageResult] = []
        var allSucceeded = true
        let totalStages = request.flow.stages.count

        for (index, stage) in request.flow.stages.enumerated() {
            if checkpoint.stages[index].status == .completed {
                onProgress("Skipping completed stage \(index + 1)/\(totalStages): \(stage.name)")
                continue
            }
            if ExecutionContext.isCancellationRequested {
                allSucceeded = false
                let stoppedAt = Date()
                checkpoint.status = .stopped
                checkpoint.detail = "Cancelled before stage '\(stage.name)'"
                checkpoint.finished = stoppedAt
                checkpoint.updated = stoppedAt
                try? store.saveFlowCheckpoint(checkpoint)
                break
            }
            if let deadline = request.deadline, Date() >= deadline {
                allSucceeded = false
                let stoppedAt = Date()
                checkpoint.status = .stopped
                checkpoint.detail = "Execution window ended before stage '\(stage.name)'"
                checkpoint.finished = stoppedAt
                checkpoint.updated = stoppedAt
                try? store.saveFlowCheckpoint(checkpoint)
                break
            }

            let stageNow = Date()
            checkpoint.currentStageIndex = index
            checkpoint.currentStageName = stage.name
            checkpoint.stages[index].status = .running
            if checkpoint.stages[index].started == nil { checkpoint.stages[index].started = stageNow }
            checkpoint.stages[index].finished = nil
            checkpoint.updated = stageNow
            try store.saveFlowCheckpoint(checkpoint)

            let plan = Self.stagePlan(for: stage, index: index, request: request, baseConfig: baseConfig)
            onStageStart(plan.effectiveStage, index + 1, totalStages)

            let result: RunResult
            do {
                result = try await runner.executeInternal(
                    plan.runRequest, harnesses: stage.harness == nil ? harnesses : nil,
                    reviewer: stage.reviewer == nil ? reviewer : nil, missionOverride: plan.missionOverride, acquireLock: false,
                    existingStore: store, existingStopFile: stopFile, onEvent: onEvent, onProgress: onProgress,
                    onOutput: onOutput, onIteration: onIteration)
            } catch {
                let failedAt = Date()
                checkpoint.stages[index].status = .failed
                checkpoint.stages[index].finished = failedAt
                checkpoint.status = .stopped
                checkpoint.detail = String(describing: error)
                checkpoint.finished = failedAt
                checkpoint.updated = failedAt
                try? store.saveFlowCheckpoint(checkpoint)
                throw error
            }

            for archived in result.archivedFiles where !archivedFiles.contains(archived) { archivedFiles.append(archived) }

            let succeeded = Self.stageSucceeded(stage, result: result)
            stageResults.append(FlowStageResult(name: stage.name, result: result, succeeded: succeeded))

            let finishedAt = Date()
            checkpoint.stages[index].iterations += result.records.count
            checkpoint.stages[index].stopReason = result.stopReason
            if let lastID = result.records.last?.id { checkpoint.stages[index].lastRecordID = lastID }
            checkpoint.stages[index].finished = finishedAt
            checkpoint.stages[index].status = succeeded ? .completed : .failed
            checkpoint.archivedFiles = archivedFiles
            checkpoint.updated = finishedAt
            if !succeeded {
                checkpoint.status = .stopped
                checkpoint.detail = "Stage '\(stage.name)' stopped (\(result.stopReason.rawValue))"
                checkpoint.finished = finishedAt
                try store.saveFlowCheckpoint(checkpoint)
                allSucceeded = false
                break
            }
            try store.saveFlowCheckpoint(checkpoint)
        }

        return (stageResults, allSucceeded)
    }
}

/// Outcome of a flow's post-stage delivery action.
struct FlowFinalizationResult: Sendable {
    let squashResult: SquashResult?
    let pullRequest: String?
    let succeeded: Bool
}

/// Executes a flow's final delivery action (`squash`, `push`, `pr`, or `none`) and persists completion state.
struct FlowFinalizer: Sendable {
    let runner: Runner

    func finalize(
        request: FlowRunRequest, prepared: PreparedFlowRun, repository: Workspace, store: StateStore,
        stageResults: [FlowStageResult], harnesses: [any HarnessAdapter]?, checkpoint: inout FlowCheckpoint,
        onEvent: @escaping (ExecutionEvent) -> Void, onProgress: @escaping (String) -> Void
    ) async throws -> FlowFinalizationResult {
        checkpoint.currentStageIndex = nil
        checkpoint.currentStageName = nil

        var squashResult: SquashResult?
        var pullRequestURL: String?

        if !checkpoint.finalActionCompleted && prepared.finalAction != .none {
            if ExecutionContext.isCancellationRequested {
                let stoppedAt = Date()
                checkpoint.status = .stopped
                checkpoint.detail = "Cancelled before final action '\(prepared.finalAction.rawValue)'"
                checkpoint.finished = stoppedAt
                checkpoint.updated = stoppedAt
                try store.saveFlowCheckpoint(checkpoint)
                return FlowFinalizationResult(squashResult: nil, pullRequest: nil, succeeded: false)
            }
            if let deadline = request.deadline, Date() >= deadline {
                let stoppedAt = Date()
                checkpoint.status = .stopped
                checkpoint.detail = "Execution window ended before final action '\(prepared.finalAction.rawValue)'"
                checkpoint.finished = stoppedAt
                checkpoint.updated = stoppedAt
                try store.saveFlowCheckpoint(checkpoint)
                return FlowFinalizationResult(squashResult: nil, pullRequest: nil, succeeded: false)
            }

            if prepared.configuration.workspace.delivery == .git, repository.isGit, let workingBranch = prepared.sharedBranch {
                checkpoint.updated = Date()
                try store.saveFlowCheckpoint(checkpoint)
                do {
                    switch prepared.finalAction {
                    case .none: break
                    case .squash:
                        squashResult = try await performSquash(
                            request: request, prepared: prepared, workingBranch: workingBranch, repository: repository,
                            store: store, stageResults: stageResults, harnesses: harnesses, checkpointID: checkpoint.id,
                            onEvent: onEvent, onProgress: onProgress)
                    case .push, .pr:
                        pullRequestURL = try await performPushAndPullRequest(
                            request: request, prepared: prepared, workingBranch: workingBranch, repository: repository,
                            store: store, checkpoint: checkpoint, onProgress: onProgress)
                    }
                } catch {
                    let failedAt = Date()
                    checkpoint.status = .stopped
                    checkpoint.detail = "Final action '\(prepared.finalAction.rawValue)' failed: \(error)"
                    checkpoint.finished = failedAt
                    checkpoint.updated = failedAt
                    try? store.saveFlowCheckpoint(checkpoint)
                    throw error
                }
            }
        }

        let completedAt = Date()
        checkpoint.finalActionCompleted = true
        if let commit = squashResult?.commit { checkpoint.squashCommit = commit }
        if let pullRequestURL { checkpoint.pullRequest = pullRequestURL }
        checkpoint.status = .completed
        checkpoint.detail = nil
        checkpoint.finished = completedAt
        checkpoint.updated = completedAt
        try store.saveFlowCheckpoint(checkpoint)
        return FlowFinalizationResult(squashResult: squashResult, pullRequest: pullRequestURL, succeeded: true)
    }

    private func performSquash(
        request: FlowRunRequest, prepared: PreparedFlowRun, workingBranch: String, repository: Workspace, store: StateStore,
        stageResults: [FlowStageResult], harnesses: [any HarnessAdapter]?, checkpointID: String,
        onEvent: @escaping (ExecutionEvent) -> Void, onProgress: @escaping (String) -> Void
    ) async throws -> SquashResult? {
        guard let targetBase = prepared.sharedBase,
            await GitDelivery.branchHasTreeChanges(sourceBranch: workingBranch, targetBranch: targetBase, in: repository)
        else { return nil }

        let deleteBranch = request.deleteBranchOnSquash ?? request.flow.deleteBranchOnSquash
        var squashHarness = harnesses?.first
        if squashHarness == nil {
            squashHarness =
                (try? await Harnesses.selectAll(configuration: prepared.configuration, directory: repository.root, yolo: false))?
                .first
        }
        let squashBudget = min(
            prepared.configuration.limits.timeoutSeconds, request.deadline?.timeIntervalSinceNow ?? .infinity)
        let result = try await runner.squashLocked(
            repo: repository, configuration: prepared.configuration, sourceBranch: workingBranch, targetBranch: targetBase,
            harness: squashHarness, useHarness: true, deleteBranch: deleteBranch, store: store,
            deadline: ProcessInfo.processInfo.systemUptime + max(30, squashBudget), onProgress: onProgress)
        onProgress("Squashed \(workingBranch) into \(targetBase) (\(result.commit.prefix(12)))")
        let lastRecord = stageResults.last?.result.records.last
        onEvent(
            ExecutionEvent(
                type: .squashed, sessionID: lastRecord?.sessionID ?? checkpointID, workspace: repository.root.path,
                record: lastRecord, outcome: "squashed"))
        return result
    }

    private func performPushAndPullRequest(
        request: FlowRunRequest, prepared: PreparedFlowRun, workingBranch: String, repository: Workspace, store: StateStore,
        checkpoint: FlowCheckpoint, onProgress: @escaping (String) -> Void
    ) async throws -> String? {
        let targetRef = "refs/heads/" + workingBranch
        guard let commit = await repository.refAsync(targetRef) else { return nil }
        let timeout = max(
            30, min(prepared.configuration.limits.timeoutSeconds, request.deadline?.timeIntervalSinceNow ?? .infinity))
        try await GitDelivery.pushBranch(
            workingBranch, remote: prepared.configuration.git.remote, in: repository, commands: runner.commands,
            timeout: timeout)
        onProgress("Pushed \(workingBranch) (\(commit.prefix(12)))")
        guard prepared.finalAction == .pr, let targetBase = prepared.sharedBase else { return nil }

        let pullRequestURL = try await GitDelivery.publishPullRequest(
            pullRequests: runner.pullRequests, repository: repository, store: store, branch: workingBranch, base: targetBase,
            title: "\(runner.agent.name): \(request.flow.name)",
            body: GitDelivery.flowPullRequestBody(
                flowName: request.flow.name, agentName: runner.agent.name, stages: checkpoint.stages),
            bodyFilename: "flow-pr-\(UUID().uuidString.lowercased()).md", forge: prepared.configuration.git.forge,
            remote: prepared.configuration.git.remote, timeout: timeout)
        onProgress("Pull request: \(pullRequestURL)")
        return pullRequestURL
    }
}
