import Foundation

public final class Runner {
    private var eventHandler: (ExecutionEvent) -> Void = { _ in }
    func emit(_ type: ExecutionEvent.Kind, record: Record, outcome: String? = nil) {
        eventHandler(
            ExecutionEvent(
                type: type, sessionID: record.sessionID, workspace: record.repository, record: record, outcome: outcome))
    }
    func beginPhase(
        _ phase: String, record: inout Record, started: inout TimeInterval, store: StateStore, onProgress: (String) -> Void
    ) throws {
        record.finishPhase(started: started)
        record.phase = phase
        started = ProcessInfo.processInfo.systemUptime
        try store.save(record)
        onProgress(phase + "…")
        emit(.phaseStarted, record: record)
        switch phase {
        case "Harness": emit(.harnessStarted, record: record)
        case "Verification": emit(.verificationStarted, record: record)
        case "Independent review": emit(.reviewStarted, record: record)
        default: break
        }
    }

    private let commands = CommandRunner()
    var pullRequests = PullRequests()
    public let agent: AgentDefinition
    public init(agent: AgentDefinition = .generic) { self.agent = agent }

    public func prompt(at directory: URL, configuration: Configuration? = nil, dataDirectory: URL? = nil) throws -> String {
        let repo = try Workspace(at: directory)
        var config = try configuration ?? Configuration.load(workspace: repo, agent: agent)
        let resolvedMission = try config.resolvedMission(workspace: repo, agent: agent)
        let mission = resolvedMission.markdown
        config.completionCriteria = resolvedMission.completionCriteria
        let store = try StateStore(repository: repo, dataDirectory: dataDirectory, agent: agent)
        let recent = try store.recent(branch: try targetBranch(configuration: config, repository: repo))
        return Planner.prompt(
            mission: mission, instructions: config.instructions, recent: recent, configuration: config,
            templates: agent.templates)
    }

    private func targetBranch(configuration: Configuration, repository: Workspace) throws -> String {
        if let branch = configuration.gitBranch { return branch }
        if configuration.delivery != .local, let branch = agent.gitBranch { return branch }
        return try repository.currentBranch()
    }

    private func resolve(_ configuration: Configuration, repository: Workspace) throws -> Configuration {
        var configuration = configuration
        if configuration.mode == .io {
            if configuration.inputPath == "input" {
                configuration.inputPath = try WorkspaceFiles.conventionalDirectory("input", in: repository.root)
                    .lastPathComponent
            }
            if configuration.outputPath == "output" {
                configuration.outputPath = try WorkspaceFiles.conventionalDirectory("output", in: repository.root)
                    .lastPathComponent
            }
            try configuration.validate()
        }
        if configuration.delivery == .git && configuration.gitAction == .pr {
            let base = try configuration.base ?? repository.currentBranch()
            _ = try repository.git(["check-ref-format", "--branch", base])
            configuration.base = base
            if configuration.gitBranch == nil {
                // Use a sibling name to avoid collisions with an existing default branch.
                let prefix = (agent.gitBranch ?? agent.executableName).replacingOccurrences(of: "/", with: "-")
                configuration.gitBranch = "\(prefix)-change-\(UUID().uuidString.lowercased().prefix(8))"
            }
            guard configuration.gitBranch != base else {
                throw AgentError.message("A PR topic branch must differ from its base")
            }
            try pullRequests.check(repository: repository, timeout: configuration.timeoutSeconds)
        } else {
            configuration.gitBranch = try targetBranch(configuration: configuration, repository: repository)
        }
        return configuration
    }

    private func snapshot(
        repository: Workspace, at directory: URL, baseline: String, index: URL, outputPath: String? = nil
    ) throws -> String {
        defer { try? FileManager.default.removeItem(at: index) }
        let environment = ["GIT_INDEX_FILE": index.path]
        try repository.git(["read-tree", baseline], at: directory, environment: environment)
        try repository.git(["add", "--all", "--", ".", ":(exclude).build"], at: directory, environment: environment)
        if let outputPath, FileManager.default.fileExists(atPath: directory.appendingPathComponent(outputPath).path) {
            try repository.git(
                ["--literal-pathspecs", "add", "--all", "--force", "--", outputPath], at: directory, environment: environment)
        }
        return try repository.git(["write-tree"], at: directory, environment: environment)
    }

    public func status(at directory: URL, dataDirectory: URL? = nil) throws -> Record? {
        try StateStore(repository: Workspace(at: directory), dataDirectory: dataDirectory, agent: agent).latest
    }

    public func stop(at directory: URL) throws {
        let repo = try Workspace(at: directory)
        do {
            let lock = try RepositoryLock(at: repo.commonDirectory.appendingPathComponent(agent.executableName + ".lock"))
            lock.release()
            throw AgentError.message("No active agent run for this workspace")
        } catch AgentError.workspaceBusy {}
        try Data().write(to: repo.commonDirectory.appendingPathComponent(agent.executableName + ".stop"), options: .atomic)
    }

    public func history(at directory: URL, dataDirectory: URL? = nil) throws -> [Record] {
        try StateStore(repository: Workspace(at: directory), dataDirectory: dataDirectory, agent: agent).history()
    }

    public func execute(
        _ request: RunRequest, harnesses: [any HarnessAdapter]? = nil, reviewer: (any HarnessAdapter)? = nil,
        onEvent: @escaping (ExecutionEvent) -> Void = { _ in }, onHarnessesSelected: ([String]) -> Void = { _ in },
        onProgress: (String) -> Void = { _ in }, onIteration: (Record) -> Void = { _ in }
    ) throws -> RunResult {
        let repo = try Workspace(at: request.directory)
        var configuration = try request.configuration ?? Configuration.load(workspace: repo, agent: agent)
        try configuration.validate(workspace: repo)
        let branchWasExplicit = configuration.gitBranch != nil
        configuration.protectedPaths.append(agent.executableName + ".json")
        let resolvedMission = try configuration.resolvedMission(workspace: repo, agent: agent)
        let mission = resolvedMission.markdown
        configuration.completionCriteria = resolvedMission.completionCriteria
        let harnesses =
            try harnesses ?? Harnesses.selectAll(configuration: configuration, directory: request.directory, yolo: request.yolo)
        guard !harnesses.isEmpty else { throw AgentError.message("At least one harness is required") }
        onHarnessesSelected(harnesses.map(\.name))
        let deadline = request.deadline
        let force = request.force
        let skipChecks = request.skipChecks
        let dataDirectory = request.dataDirectory
        let sessionLock = try RepositoryLock(at: repo.commonDirectory.appendingPathComponent(agent.executableName + ".lock"))
        defer { sessionLock.release() }
        let store = try StateStore(repository: repo, dataDirectory: dataDirectory, agent: agent)
        let stop = repo.commonDirectory.appendingPathComponent(agent.executableName + ".stop")
        try? FileManager.default.removeItem(at: stop)
        defer { try? FileManager.default.removeItem(at: stop) }
        return try ExecutionContext.$stopFile.withValue(stop) {
            configuration = try resolve(configuration, repository: repo)
            for harness in harnesses { try harness.detect(in: repo.root) }
            let reviewer = try reviewer ?? Harnesses.selectReviewer(configuration: configuration, directory: repo.root)
            try reviewer?.detect(in: repo.root)
            let sessionID = UUID().uuidString.lowercased()
            let previousHandler = eventHandler
            eventHandler = onEvent
            onEvent(ExecutionEvent(type: .runStarted, sessionID: sessionID, workspace: repo.root.path))
            var stopReason = RunStopReason.iterationLimit
            var runOutcome = "run_failed"
            defer {
                onEvent(
                    ExecutionEvent(type: .runFinished, sessionID: sessionID, workspace: repo.root.path, outcome: runOutcome))
                eventHandler = previousHandler
            }
            let queue =
                try configuration.mode == .tasks
                ? TaskQueue(
                    workspace: repo, path: configuration.tasksPath, reports: configuration.taskReports,
                    templates: agent.templates) : nil
            defer { queue?.lock.release() }
            if let queue {
                configuration.tasksPath = String(queue.root.path.dropFirst(repo.root.path.count + 1))
                let literal = configuration.tasksPath.map { "\\*?[]".contains($0) ? "\\" + String($0) : String($0) }.joined()
                configuration.protectedPaths += [literal, literal + "/*"]
            }
            var activeTask: (url: URL, text: String, resumed: Bool)?
            var records: [Record] = []
            var failures = 0
            var empty = 0
            for index in 0..<configuration.maxIterations {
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
                            taskPath: configuration.tasksPath + "/wip/" + selected.url.lastPathComponent))
                }
                var iterationConfig = configuration
                var iterationMission = mission
                if let activeTask {
                    iterationConfig.completionCriteria =
                        "The active task is fully fulfilled, with its requested results verified. "
                        + (configuration.completionCriteria ?? "")
                    iterationMission = agent.templates.renderKnown(
                        "tasks.assignment", values: ["mission": mission, "assignment": activeTask.text])
                }
                onProgress("Iteration \(index + 1) of \(configuration.maxIterations)")
                let budget = min(configuration.timeoutSeconds, deadline?.timeIntervalSinceNow ?? .infinity)
                let harness = harnesses[index % harnesses.count]
                var record = try iteration(
                    repo: repo, config: iterationConfig, harness: harness, reviewer: reviewer, store: store,
                    sessionID: sessionID, mission: iterationMission,
                    taskPath: activeTask.map { configuration.tasksPath + "/wip/" + $0.url.lastPathComponent },
                    deadline: ProcessInfo.processInfo.systemUptime + budget, force: force, branchWasExplicit: branchWasExplicit,
                    skipChecks: skipChecks, onProgress: onProgress)
                if let queue, let task = activeTask, record.outcome == "completed", !record.terminal {
                    do {
                        try queue.complete(task.url, expected: task.text)
                        onEvent(
                            ExecutionEvent(
                                type: .taskCompleted, sessionID: sessionID, workspace: repo.root.path, record: record,
                                taskPath: configuration.tasksPath + "/done/" + task.url.lastPathComponent))
                        activeTask = nil
                    } catch {
                        record.outcome = "task_transition_failed"
                        record.terminal = true
                        record.detail = String(describing: error)
                        try store.save(record)
                    }
                }
                if configuration.taskReports, let queue,
                    let task = activeTask?.url ?? record.taskPath.map({ repo.root.appendingPathComponent($0) })
                {
                    let summary =
                        record.task?.split(separator: "\n").first.map { String($0.prefix(100)) } ?? "Improve workspace"
                    let taskRecords = (records + [record]).filter { $0.taskPath == record.taskPath }
                    let message =
                        try taskRecords.compactMap(\.commit).last.map { try repo.git(["log", "-1", "--format=%B", $0]) }
                        ?? (agent.executableName + ": " + summary)
                    try queue.report(task: task, records: records + [record], message: message)
                }
                records.append(record)
                emit(.iterationFinished, record: record)
                if !record.succeeded || record.terminal { emit(.failure, record: record) }
                runOutcome = record.terminal ? "run_failed" : record.outcome
                onIteration(record)
                failures = record.succeeded ? 0 : failures + 1
                empty = record.succeeded && record.paths.isEmpty && record.outcome != "completed" ? empty + 1 : 0
                if record.outcome == "cancelled" {
                    stopReason = .cancelled
                } else if record.outcome == "timed_out" {
                    stopReason = .timedOut
                } else if record.terminal {
                    stopReason = .terminalFailure
                } else if record.outcome == "completed", queue == nil {
                    stopReason = .missionCompleted
                } else if failures >= configuration.failureLimit {
                    stopReason = .failureLimit
                } else if empty >= configuration.saturationLimit {
                    stopReason = .saturationLimit
                } else {
                    continue
                }
                break
            }
            return RunResult(sessionID: sessionID, records: records, stopReason: stopReason)
        }
    }

    public func run(
        at directory: URL, configuration: Configuration? = nil, harness: (any HarnessAdapter)? = nil, dataDirectory: URL? = nil,
        force: Bool = false, skipChecks: Bool = false, reviewer: (any HarnessAdapter)? = nil,
        onEvent: @escaping (ExecutionEvent) -> Void = { _ in }, onProgress: (String) -> Void = { _ in }
    ) throws -> Record {
        let repo = try Workspace(at: directory)
        var config = try configuration ?? Configuration.load(workspace: repo, agent: agent)
        config.maxIterations = 1
        guard
            let record = try execute(
                RunRequest(
                    directory: directory, configuration: config, dataDirectory: dataDirectory, force: force,
                    skipChecks: skipChecks), harnesses: harness.map { [$0] }, reviewer: reviewer, onEvent: onEvent,
                onProgress: { message in if message != "Iteration 1 of 1" { onProgress(message) } }
            ).records.first
        else { throw AgentError.message("No iteration started (cancelled or no tasks remain)") }
        return record
    }

    private func iteration(
        repo: Workspace, config: Configuration, harness: any HarnessAdapter, reviewer: (any HarnessAdapter)?, store: StateStore,
        sessionID: String, mission: String, taskPath: String?, deadline: TimeInterval, force: Bool, branchWasExplicit: Bool,
        skipChecks: Bool, onProgress: (String) -> Void
    ) throws -> Record {
        let history = try store.latest
        if let previous = history, previous.outcome == "running" {
            var recovered = previous
            if repo.isGit, let commit = previous.commit, repo.ref("refs/heads/" + previous.branch) == commit {
                recovered.outcome = "committed"
                try store.own(branch: previous.branch, commit: commit)
            } else {
                recovered.outcome = "interrupted"
            }
            recovered.phase = nil
            recovered.finished = Date()
            recovered.detail =
                repo.isGit
                ? "Recovered after interruption. Inspect abandoned worktrees at " + store.directory.path
                : "Recovered after interruption. Ordinary workspace edits may remain; inspect the workspace before continuing."
            try store.save(recovered)
        }
        if !repo.isGit {
            return try directIteration(
                repo: repo, config: config, harness: harness, reviewer: reviewer, store: store, sessionID: sessionID,
                mission: mission, taskPath: taskPath, deadline: deadline, skipChecks: skipChecks, onProgress: onProgress)
        }
        let base = try repo.git(["rev-parse", "--verify", "--end-of-options", (config.base ?? "HEAD") + "^{commit}"])
        let branch = try targetBranch(configuration: config, repository: repo)
        _ = try repo.git(["check-ref-format", "--branch", branch])
        let recent = try store.recent(branch: branch)
        let target = "refs/heads/" + branch
        let originalTarget = repo.ref(target)
        var destination = try repo.checkout(for: target)
        // Application-default agent branches retain ownership protection. Explicit
        // branch selection authorizes advancing an existing user branch.
        let requireOwnership = !branchWasExplicit && agent.gitBranch != nil && destination == nil && config.delivery != .local
        if let originalTarget, !force, requireOwnership {
            guard try store.ownedBranches()[branch] == originalTarget else {
                throw AgentError.message(
                    "Target branch is not owned by this agent or was changed externally. Choose a new --branch or use --force to continue from the existing branch tip."
                )
            }
        }
        let baseline = originalTarget ?? base
        if let originalTarget, !force, requireOwnership, !repo.isAncestor(base, originalTarget) {
            throw AgentError.message(
                "Agent branch diverged from the configured base. Choose a new --branch or use --force to continue from its tip without rewriting history."
            )
        }
        if force, let originalTarget {
            try store.own(branch: branch, commit: originalTarget)
            onProgress("Using existing branch \(branch) at \(originalTarget.prefix(12))")
        }
        if config.delivery == .local, destination == nil {
            let path = store.directory.appendingPathComponent("checkout-" + UUID().uuidString.lowercased())
            if originalTarget == nil {
                try repo.git(["worktree", "add", "-b", branch, path.path, baseline])
            } else {
                try repo.git(["worktree", "add", path.path, branch])
            }
            destination = path
        }
        let id = UUID().uuidString.lowercased()
        let worktree = store.directory.appendingPathComponent("worktree-" + id)
        var record = Record(
            id: id, sessionID: sessionID, harness: harness.name, repository: repo.root.path, branch: branch, started: Date(),
            outcome: "running", baseline: baseline)
        record.taskPath = taskPath
        record.delivery = config.delivery
        record.gitAction = config.delivery == .local ? nil : config.gitAction
        record.mode = config.mode
        record.checkout = destination?.path
        emit(.iterationStarted, record: record)
        let snapshotIndex = store.directory.appendingPathComponent("snapshot-" + id)
        let initialTree =
            try config.delivery == .local
            ? snapshot(
                repository: repo, at: destination!, baseline: baseline, index: snapshotIndex,
                outputPath: config.mode == .io ? config.outputPath : nil) : repo.git(["rev-parse", baseline + "^{tree}"])
        try store.save(record)
        var phaseStarted = ProcessInfo.processInfo.systemUptime
        func beginPhase(_ phase: String) throws {
            try self.beginPhase(phase, record: &record, started: &phaseStarted, store: store, onProgress: onProgress)
        }
        func remaining() throws -> TimeInterval { try ExecutionContext.remaining(until: deadline) }
        func checks(_ values: [String], at directory: URL, baseline: Bool) throws {
            try executeChecks(
                values, at: directory, baseline: baseline, record: &record, store: store, deadline: deadline,
                configuration: config, sourceRoot: repo.root)
        }

        var worktrees: [URL] = []
        func addWorktree(_ directory: URL) throws {
            try repo.git(["worktree", "add", "--detach", directory.path, baseline])
            worktrees.append(directory)
            if config.delivery == .local { try repo.git(["read-tree", "--reset", "-u", initialTree], at: directory) }
        }
        func stage(at directory: URL) throws {
            // Git add reports errors for explicit ignored exclusions on some versions.
            let tracked = try repo.git(["ls-files", "-v", "-z"], at: directory)
            let paths = try tracked.split(separator: "\0").map { entry in
                guard entry.hasPrefix("H ") else { throw AgentError.message("Unsupported index entry in isolated worktree") }
                return String(entry.dropFirst(2)) + "\0"
            }.joined()
            let untracked = try repo.git(
                ["ls-files", "--others", "--exclude-standard", "-z", "--", ".", ":(exclude).build"], at: directory)
            if !paths.isEmpty || !untracked.isEmpty {
                let pathspec = store.directory.appendingPathComponent("paths-" + id)
                defer { try? FileManager.default.removeItem(at: pathspec) }
                try Data((paths + untracked).utf8).write(to: pathspec, options: .atomic)
                try repo.git(
                    ["--literal-pathspecs", "add", "--all"] + (config.mode == .io ? ["--force"] : []) + [
                        "--pathspec-file-nul", "--pathspec-from-file=" + pathspec.path,
                    ], at: directory)
            }
            if config.mode == .io,
                FileManager.default.fileExists(atPath: directory.appendingPathComponent(config.outputPath).path)
            {
                try repo.git(["--literal-pathspecs", "add", "--all", "--force", "--", config.outputPath], at: directory)
            }
        }
        do {
            _ = try remaining()
            try beginPhase("Setup")
            try addWorktree(worktree)
            let refs = try repo.refs()
            let resolvedVerification = config.verificationCommands(at: worktree)
            func assertGit(at directory: URL) throws {
                guard try repo.git(["rev-parse", "HEAD"], at: directory) == baseline,
                    try repo.git(["rev-parse", "--abbrev-ref", "HEAD"], at: directory) == "HEAD", try repo.refs() == refs
                else {
                    record.terminal = true
                    throw AgentError.message("Harness or checks changed HEAD or repository refs")
                }
            }
            let verification = skipChecks ? [] : resolvedVerification
            let baselineCommands = skipChecks ? [] : (config.baseline ?? resolvedVerification)
            if baselineCommands.isEmpty {
                onProgress("Baseline skipped (empty command list)")
            } else {
                try beginPhase("Baseline")
                try checks(baselineCommands, at: worktree, baseline: true)
            }
            try assertGit(at: worktree)
            try stage(at: worktree)
            guard try repo.git(["write-tree"], at: worktree) == initialTree else {
                throw AgentError.message("Baseline checks modified repository files")
            }
            _ = try remaining()
            try beginPhase("Harness")
            let response: CommandResult
            do {
                response = try executeHarness(
                    harness, mission: mission, config: config, recent: recent, workspace: worktree, staging: store.directory,
                    sourceRoot: repo.root, timeout: try remaining())
            } catch {
                record.outcome = ExecutionContext.isCancellationRequested ? "cancelled" : "harness_failed"
                throw error
            }
            emit(.harnessFinished, record: record)
            try beginPhase("Review")
            record.task = String(response.output.suffix(8192))
            _ = try remaining()
            if response.timedOut { throw AgentError.timedOut }
            guard response.status == 0 else {
                record.outcome = "harness_failed";
                throw AgentError.message("Harness exited \(response.status): \(response.output.suffix(2000))")
            }
            try assertGit(at: worktree)
            try stage(at: worktree)
            record.paths = try repo.git(
                ["diff", "--cached", "--no-renames", "--name-only", "-z", initialTree, "--"], at: worktree
            ).split(separator: "\0").map(String.init)
            if record.paths.isEmpty && !Planner.claimsCompletion(response.output, configuration: config) {
                record.outcome = "no_candidate"
            } else {
                try validate(
                    paths: record.paths, repository: repo, worktree: worktree, baseline: initialTree,
                    limit: config.maxChangedFiles, protectedPaths: config.protectedPaths, allowBinary: config.mode == .io)
                let tree = try repo.git(["write-tree"], at: worktree)
                if config.mode != .io { _ = try repo.git(["diff", "--cached", "--check", initialTree, "--"], at: worktree) }
                _ = try remaining()
                if verification.isEmpty {
                    onProgress("Verification skipped (empty command list)")
                } else {
                    try beginPhase("Verification")
                }
                let verificationTree = store.directory.appendingPathComponent("verify-" + id)
                try addWorktree(verificationTree)
                try repo.git(["read-tree", "--reset", "-u", tree], at: verificationTree)
                try checks(verification, at: verificationTree, baseline: false)
                emit(.verificationFinished, record: record)
                try assertGit(at: verificationTree)
                guard record.checks.allSatisfy({ $0.status == 0 }) else {
                    record.outcome = "verification_failed"
                    throw AgentError.message("Required verification failed; no commit created")
                }
                try stage(at: verificationTree)
                guard try repo.git(["write-tree"], at: verificationTree) == tree else {
                    throw AgentError.message("Verification modified the proposed change")
                }
                if let reviewer {
                    try beginPhase("Independent review")
                    let diff = try repo.git(["diff", "--no-ext-diff", "--no-textconv", initialTree, tree, "--"], at: worktree)
                    try review(
                        reviewer, record: &record,
                        mission: mission + "\n" + Planner.completionContext(config, templates: agent.templates),
                        workspace: verificationTree, staging: store.directory, configuration: config, sourceRoot: repo.root,
                        changes: String(diff.prefix(100_000)), deadline: deadline)
                    try assertGit(at: worktree)
                    try assertGit(at: verificationTree)
                    try stage(at: worktree)
                    guard try repo.git(["write-tree"], at: worktree) == tree else {
                        throw AgentError.message("Candidate changed during review")
                    }
                }
                _ = try remaining()
                try beginPhase("Publication")
                guard repo.ref(target) == (originalTarget ?? (config.delivery == .local ? baseline : nil)) else {
                    throw AgentError.message("Target branch changed during the run")
                }
                let summary = response.output.split(separator: "\n").first.map { String($0.prefix(100)) } ?? "Improve workspace"
                if record.paths.isEmpty {
                    if config.delivery == .local {
                        guard let destination, try repo.git(["symbolic-ref", "--quiet", "HEAD"], at: destination) == target,
                            try snapshot(
                                repository: repo, at: destination, baseline: baseline, index: snapshotIndex,
                                outputPath: config.mode == .io ? config.outputPath : nil) == initialTree
                        else {
                            throw AgentError.message("Destination checkout changed during the run; completion was not accepted")
                        }
                    }
                    record.outcome = "no_candidate"
                } else if config.delivery == .local {
                    guard let destination, try repo.git(["symbolic-ref", "--quiet", "HEAD"], at: destination) == target,
                        try snapshot(
                            repository: repo, at: destination, baseline: baseline, index: snapshotIndex,
                            outputPath: config.mode == .io ? config.outputPath : nil) == initialTree
                    else {
                        throw AgentError.message(
                            "Destination checkout changed during the run; proposed changes were not applied")
                    }
                    let patch = store.directory.appendingPathComponent("patch-" + id)
                    defer { try? FileManager.default.removeItem(at: patch) }
                    try repo.git([
                        "diff", "--binary", "--no-ext-diff", "--no-textconv", "--output=" + patch.path, initialTree, tree, "--",
                    ])
                    try repo.git(["apply", "--check", patch.path], at: destination)
                    try repo.git(["apply", patch.path], at: destination)
                    record.outcome = "changed"
                } else {
                    let commit = try repo.git(
                        ["commit-tree", tree, "-p", baseline, "-m", agent.executableName + ": " + summary], at: worktree,
                        environment: try config.commitEnvironment())
                    record.commit = commit
                    try store.save(record)
                    _ = try remaining()
                    let currentCheckout = try repo.checkout(for: target)
                    if let destination = currentCheckout {
                        guard try repo.git(["symbolic-ref", "--quiet", "HEAD"], at: destination) == target else {
                            throw AgentError.message("Destination checkout changed branches during the run")
                        }
                        try repo.git(["merge", "--ff-only", "--no-edit", commit], at: destination)
                        guard repo.ref(target) == commit else {
                            throw AgentError.message("Target branch changed during publication")
                        }
                        record.checkout = destination.path
                    } else {
                        try repo.git([
                            "update-ref", "--no-deref", target, commit,
                            originalTarget ?? String(repeating: "0", count: baseline.count),
                        ])
                    }
                    record.outcome = "committed"
                    try store.own(branch: branch, commit: commit)
                }
            }
            // A retry can finish a failed push or PR without manufacturing a new commit.
            var remoteChanges = record.outcome == "committed"
            if record.outcome == "no_candidate", let commit = repo.ref(target) {
                if config.delivery == .git && config.gitAction == .push { remoteChanges = true }
                if config.delivery == .git && config.gitAction == .pr {
                    // Compare trees without rendering a potentially large diff or invoking diff drivers.
                    remoteChanges =
                        try repo.git(["rev-parse", base + "^{tree}"]) != repo.git(["rev-parse", commit + "^{tree}"])
                }
            }
            if config.delivery == .git, [.push, .pr].contains(config.gitAction), let commit = repo.ref(target), remoteChanges {
                record.commit = commit
                record.outcome = "committed"
                try store.save(record)
                _ = try remaining()
                let pushed = try commands.run(
                    "/usr/bin/env", ["git", "-c", "core.hooksPath=/dev/null", "push", "--", "origin", target + ":" + target],
                    cwd: repo.root, timeout: try remaining(), environment: ["GIT_TERMINAL_PROMPT": "0"])
                _ = try remaining()
                guard pushed.status == 0 else { throw AgentError.message("Push failed: \(pushed.output)") }
                record.outcome = "pushed"
                try store.save(record)
                if config.gitAction == .pr {
                    let body = store.directory.appendingPathComponent("pr-" + id + ".md")
                    defer { try? FileManager.default.removeItem(at: body) }
                    let summary = record.task?.split(separator: "\n").first.map(String.init) ?? "Improve workspace"
                    try Data(
                        "\(summary)\n\nAutomated change by \(agent.name).\n\nVerification: \(record.checks.count) checks passed.\n"
                            .utf8
                    ).write(to: body, options: .atomic)
                    record.pullRequest = try pullRequests.publish(
                        repository: repo, branch: branch, base: config.base!,
                        title: agent.name + ": " + String(summary.prefix(100)), bodyFile: body, timeout: try remaining())
                    _ = try remaining()
                    record.outcome = "pr_opened"
                }

            }
            emit(.deliveryFinished, record: record)
            if Planner.claimsCompletion(response.output, configuration: config) {
                record.outcome = "completed"
                emit(.missionCompleted, record: record)
            }
        } catch {
            if record.outcome == "running" {
                let reason = String(describing: error)
                record.outcome = ["cancelled", "timed_out"].contains(reason) ? reason : "rejected"
            }
            if ["committed", "pushed", "pr_opened", "changed"].contains(record.outcome) { record.terminal = true }
            record.detail = String(describing: error)
        }
        // Cleanup must still run if persisting its phase fails.
        try? beginPhase("Cleanup")
        for directory in worktrees.reversed() {
            do {
                if ["cancelled", "timed_out"].contains(record.outcome) {
                    // Plain remove also protects ignored and untracked partial output.
                    try repo.git(["worktree", "remove", directory.path])
                } else {
                    try repo.removeDisposableWorktree(at: directory)
                }
            } catch {
                record.terminal = true
                record.detail = (record.detail.map { $0 + "\n" } ?? "") + "Cleanup failed; inspect \(directory.path): \(error)"
            }
        }
        record.finishPhase(started: phaseStarted)
        record.phase = nil
        record.finished = Date()
        try store.save(record)
        return record
    }

    private func validate(
        paths: [String], repository: Workspace, worktree: URL, baseline: String, limit: Int, protectedPaths: [String],
        allowBinary: Bool = false
    ) throws {
        guard paths.count <= limit else { throw AgentError.message("Change exceeds maxChangedFiles") }
        for path in paths { try WorkspaceFiles.validateChange(path: path, protectedPaths: protectedPaths) }
        let modes = try repository.git(["diff", "--cached", "--no-renames", "--raw", baseline, "--"], at: worktree)
        for entry in modes.split(separator: "\n") {
            let fields = entry.split(separator: " ")
            guard fields.count >= 2, ![":120000", ":160000"].contains(String(fields[0])),
                !["120000", "160000"].contains(String(fields[1]))
            else { throw AgentError.message("Symlink or submodule changes require human review") }
        }
        let diff = try repository.git(["diff", "--cached", "--numstat", baseline, "--"], at: worktree)
        guard allowBinary || !diff.split(separator: "\n").contains(where: { $0.hasPrefix("-\t-\t") }) else {
            throw AgentError.message("Binary changes require human review")
        }
        if allowBinary { return }
        let patch = try repository.git(["diff", "--cached", "--no-ext-diff", "--no-textconv", baseline, "--"], at: worktree)
        guard patch.utf8.count <= 100_000, !patch.contains("PRIVATE KEY-----"), !patch.contains("AKIA"),
            !patch.contains("ghp_"), !patch.contains("sk-proj-")
        else { throw AgentError.message("Diff exceeds safety limits or includes symlinks, submodules, or possible secrets") }
        // Removing tests/verification is deliberately conservative in the first stage.
        for line in patch.split(separator: "\n") where line.hasPrefix("-") && !line.hasPrefix("---") {
            if ["assert", "expect(", "test(", ".skip", "swift test"].contains(where: { line.lowercased().contains($0) }) {
                throw AgentError.message("Removal of verification requires human review")
            }
        }
    }
}
