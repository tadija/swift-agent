import Foundation

/// Abstracts Git worktree isolation vs. direct/proposal directory execution inside Runner's shared loop.
protocol IterationBackend: AnyObject {
    var record: Record { get set }
    var recent: [Record] { get }
    var harnessWorkspace: URL { get }
    var harnessSourceRoot: URL? { get }
    var checkSourceRoot: URL { get }
    var ioRejectionOnError: Bool { get }
    var skipsEmptyCheckPhases: Bool { get }
    var hasReviewCollectionPhase: Bool { get }
    var hasCleanupPhase: Bool { get }

    func setup() async throws
    func assertBaselineUnchanged() async throws
    func collectAndValidateCandidate(
        claimingCompletion: Bool,
        validateGitCandidate: (_ paths: [String], _ worktree: URL, _ baseline: String) async throws -> Void
    ) async throws -> (paths: [String], hasCandidate: Bool)
    func prepareVerificationWorkspace() async throws -> URL
    func assertVerificationUnchanged(at directory: URL, checksPassed: Bool) async throws
    func reviewChanges(at verificationDirectory: URL) async throws -> String
    func assertReviewUnchanged(verificationDirectory: URL) async throws
    func publish(
        response: CommandResult, hasCandidate: Bool, deadline: TimeInterval, beginPublication: () throws -> Void) async throws
    func cleanup() async
}

final class GitIterationBackend: IterationBackend {
    private let repo: Workspace
    private let config: Configuration
    private let agent: AgentDefinition
    private let store: StateStore
    private let observer: RunObserver
    private let commands: CommandRunner
    private let pullRequests: PullRequests
    private let branch: String
    private let base: String
    private let target: String
    private let originalTarget: String?
    private let baseline: String
    private let initialTree: String
    private let snapshotIndex: URL
    private let worktree: URL
    private var destination: URL?
    private var worktrees: [URL] = []
    private var refs: String = ""
    private var candidateTree: String = ""
    let recent: [Record]
    var record: Record

    var harnessWorkspace: URL { worktree }
    var harnessSourceRoot: URL? { repo.root }
    var checkSourceRoot: URL { repo.root }
    var ioRejectionOnError: Bool { false }
    var skipsEmptyCheckPhases: Bool { true }
    var hasReviewCollectionPhase: Bool { true }
    var hasCleanupPhase: Bool { true }

    init(
        repo: Workspace, config: Configuration, agent: AgentDefinition, harnessName: String, store: StateStore,
        sessionID: String, taskPath: String?, force: Bool, branchWasExplicit: Bool, observer: RunObserver,
        commands: CommandRunner, pullRequests: PullRequests, targetBranch: String
    ) async throws {
        self.repo = repo
        self.config = config
        self.agent = agent
        self.store = store
        self.observer = observer
        self.commands = commands
        self.pullRequests = pullRequests
        self.branch = targetBranch

        base = try await repo.gitAsync(["rev-parse", "--verify", "--end-of-options", (config.git.base ?? "HEAD") + "^{commit}"])
        _ = try await repo.gitAsync(["check-ref-format", "--branch", branch])
        recent = try store.recent(branch: branch)
        target = "refs/heads/" + branch
        originalTarget = await repo.refAsync(target)
        var resolvedDestination = try await repo.checkoutAsync(for: target)
        // Application-default agent branches retain ownership protection. Explicit
        // branch selection authorizes advancing an existing user branch.
        let requireOwnership =
            !branchWasExplicit && agent.gitBranch != nil && resolvedDestination == nil && config.workspace.delivery != .local
        if let originalTarget, !force, requireOwnership {
            guard try store.ownedBranches()[branch] == originalTarget else {
                throw AgentError.message(
                    "Target branch is not owned by this agent or was changed externally. Choose a new --branch or use --force to continue from the existing branch tip."
                )
            }
        }
        baseline = originalTarget ?? base
        if let originalTarget, !force, requireOwnership, await !repo.isAncestorAsync(base, originalTarget) {
            throw AgentError.message(
                "Agent branch diverged from the configured base. Choose a new --branch or use --force to continue from its tip without rewriting history."
            )
        }
        if force, let originalTarget {
            try store.own(branch: branch, commit: originalTarget)
            observer.onProgress("Using existing branch \(branch) at \(originalTarget.prefix(12))")
        }
        if config.workspace.delivery == .local, resolvedDestination == nil {
            let path = store.directory.appendingPathComponent("checkout-" + UUID().uuidString.lowercased())
            if originalTarget == nil {
                try await repo.gitAsync(["worktree", "add", "-b", branch, path.path, baseline])
            } else {
                try await repo.gitAsync(["worktree", "add", path.path, branch])
            }
            resolvedDestination = path
        }
        destination = resolvedDestination
        let id = UUID().uuidString.lowercased()
        worktree = store.directory.appendingPathComponent("worktree-" + id)
        snapshotIndex = store.directory.appendingPathComponent("snapshot-" + id)
        var initialRecord = Record(
            id: id, sessionID: sessionID, harness: harnessName, repository: repo.root.path, branch: branch, started: Date(),
            outcome: .running, baseline: baseline)
        initialRecord.taskPath = taskPath
        initialRecord.delivery = config.workspace.delivery
        initialRecord.gitAction = config.workspace.delivery == .local ? nil : config.git.action
        initialRecord.mode = config.workspace.mode
        initialRecord.checkout = resolvedDestination?.path
        record = initialRecord
        initialTree =
            try await config.workspace.delivery == .local
            ? Runner.snapshotAsync(
                repository: repo, at: resolvedDestination!, baseline: baseline, index: snapshotIndex,
                outputPath: config.workspace.mode == .io ? config.modes.io.outputDir : nil)
            : repo.gitAsync(["rev-parse", baseline + "^{tree}"])
    }

    private func addWorktree(_ directory: URL) async throws {
        try await repo.gitAsync(["worktree", "add", "--detach", directory.path, baseline])
        worktrees.append(directory)
        if config.workspace.delivery == .local {
            try await repo.gitAsync(["read-tree", "--reset", "-u", initialTree], at: directory)
        }
    }

    private func stage(at directory: URL) async throws {
        // Git add reports errors for explicit ignored exclusions on some versions.
        let tracked = try await repo.gitAsync(["ls-files", "-v", "-z"], at: directory)
        let paths = try tracked.split(separator: "\0").map { entry in
            guard entry.hasPrefix("H ") else { throw AgentError.message("Unsupported index entry in isolated worktree") }
            return String(entry.dropFirst(2)) + "\0"
        }.joined()
        let untracked = try await repo.gitAsync(
            ["ls-files", "--others", "--exclude-standard", "-z", "--", ".", ":(exclude).build"], at: directory)
        if !paths.isEmpty || !untracked.isEmpty {
            let pathspec = store.directory.appendingPathComponent("paths-" + record.id)
            defer { try? FileManager.default.removeItem(at: pathspec) }
            try Data((paths + untracked).utf8).write(to: pathspec, options: .atomic)
            try await repo.gitAsync(
                ["--literal-pathspecs", "add", "--all"] + (config.workspace.mode == .io ? ["--force"] : []) + [
                    "--pathspec-file-nul", "--pathspec-from-file=" + pathspec.path,
                ], at: directory)
        }
        if config.workspace.mode == .io,
            FileManager.default.fileExists(atPath: directory.appendingPathComponent(config.modes.io.outputDir).path)
        {
            try await repo.gitAsync(
                ["--literal-pathspecs", "add", "--all", "--force", "--", config.modes.io.outputDir], at: directory)
        }
    }

    private func assertGit(at directory: URL) async throws {
        guard try await repo.gitAsync(["rev-parse", "HEAD"], at: directory) == baseline,
            try await repo.gitAsync(["rev-parse", "--abbrev-ref", "HEAD"], at: directory) == "HEAD",
            try await repo.refsAsync() == refs
        else {
            record.terminal = true
            throw AgentError.message("Harness or checks changed HEAD or repository refs")
        }
    }

    func setup() async throws {
        try await addWorktree(worktree)
        refs = try await repo.refsAsync()
    }

    func assertBaselineUnchanged() async throws {
        try await assertGit(at: worktree)
        try await stage(at: worktree)
        guard try await repo.gitAsync(["write-tree"], at: worktree) == initialTree else {
            throw AgentError.message("Baseline checks modified repository files")
        }
    }

    func collectAndValidateCandidate(
        claimingCompletion: Bool,
        validateGitCandidate: (_ paths: [String], _ worktree: URL, _ baseline: String) async throws -> Void
    ) async throws -> (paths: [String], hasCandidate: Bool) {
        try await assertGit(at: worktree)
        try await stage(at: worktree)
        let paths = try await repo.gitAsync(
            ["diff", "--cached", "--no-renames", "--name-only", "-z", initialTree, "--"], at: worktree
        ).split(separator: "\0").map(String.init)
        if paths.isEmpty && !claimingCompletion { return (paths, false) }
        try await validateGitCandidate(paths, worktree, initialTree)
        candidateTree = try await repo.gitAsync(["write-tree"], at: worktree)
        if config.workspace.mode != .io {
            _ = try await repo.gitAsync(["diff", "--cached", "--check", initialTree, "--"], at: worktree)
        }
        return (paths, true)
    }

    func prepareVerificationWorkspace() async throws -> URL {
        let verificationTree = store.directory.appendingPathComponent("verify-" + record.id)
        try await addWorktree(verificationTree)
        try await repo.gitAsync(["read-tree", "--reset", "-u", candidateTree], at: verificationTree)
        return verificationTree
    }

    func assertVerificationUnchanged(at directory: URL, checksPassed: Bool) async throws {
        try await assertGit(at: directory)
        guard checksPassed else {
            record.outcome = .verificationFailed
            throw AgentError.message("Required verification failed; no commit created")
        }
        try await stage(at: directory)
        guard try await repo.gitAsync(["write-tree"], at: directory) == candidateTree else {
            throw AgentError.message("Verification modified the proposed change")
        }
    }

    func reviewChanges(at verificationDirectory: URL) async throws -> String {
        let diff = try await repo.gitAsync(
            ["diff", "--no-ext-diff", "--no-textconv", initialTree, candidateTree, "--"], at: worktree)
        return diff.count > 100_000 ? String(diff.prefix(100_000)) + "\n[diff truncated to 100,000 characters]" : diff
    }

    func assertReviewUnchanged(verificationDirectory: URL) async throws {
        try await assertGit(at: worktree)
        try await assertGit(at: verificationDirectory)
        try await stage(at: worktree)
        guard try await repo.gitAsync(["write-tree"], at: worktree) == candidateTree else {
            throw AgentError.message("Candidate changed during review")
        }
    }

    func publish(
        response: CommandResult, hasCandidate: Bool, deadline: TimeInterval, beginPublication: () throws -> Void
    ) async throws {
        func remaining() throws -> TimeInterval { try ExecutionContext.remaining(until: deadline) }
        if !hasCandidate {
            record.outcome = .noCandidate
        } else {
            try beginPublication()
            guard await repo.refAsync(target) == (originalTarget ?? (config.workspace.delivery == .local ? baseline : nil))
            else { throw AgentError.message("Target branch changed during the run") }
            if record.paths.isEmpty {
                if config.workspace.delivery == .local {
                    guard let destination,
                        try await repo.gitAsync(["symbolic-ref", "--quiet", "HEAD"], at: destination) == target,
                        try await Runner.snapshotAsync(
                            repository: repo, at: destination, baseline: baseline, index: snapshotIndex,
                            outputPath: config.workspace.mode == .io ? config.modes.io.outputDir : nil) == initialTree
                    else {
                        throw AgentError.message("Destination checkout changed during the run; completion was not accepted")
                    }
                }
                record.outcome = .noCandidate
            } else if config.workspace.delivery == .local {
                guard let destination, try await repo.gitAsync(["symbolic-ref", "--quiet", "HEAD"], at: destination) == target,
                    try await Runner.snapshotAsync(
                        repository: repo, at: destination, baseline: baseline, index: snapshotIndex,
                        outputPath: config.workspace.mode == .io ? config.modes.io.outputDir : nil) == initialTree
                else {
                    throw AgentError.message("Destination checkout changed during the run; proposed changes were not applied")
                }
                let patch = store.directory.appendingPathComponent("patch-" + record.id)
                defer { try? FileManager.default.removeItem(at: patch) }
                try await repo.gitAsync([
                    "diff", "--binary", "--no-ext-diff", "--no-textconv", "--output=" + patch.path, initialTree, candidateTree,
                    "--",
                ])
                try await repo.gitAsync(["apply", "--check", patch.path], at: destination)
                try await repo.gitAsync(["apply", patch.path], at: destination)
                record.archivedFiles = await AuditArchive.archiveGitChanges(
                    repo: repo, paths: record.paths, initialTree: initialTree, candidateTree: candidateTree, branch: branch,
                    store: store)
                record.outcome = .changed
            } else {
                let commit = try await repo.gitAsync(
                    [
                        "commit-tree", candidateTree, "-p", baseline, "-m",
                        Planner.commitMessage(
                            from: response.stdout, prefix: agent.executableName,
                            harness: config.git.includeHarness ? record.harness : nil),
                    ], at: worktree, environment: try config.commitEnvironment())
                record.commit = commit
                try store.save(record)
                _ = try remaining()
                let currentCheckout = try await repo.checkoutAsync(for: target)
                if let destination = currentCheckout {
                    guard try await repo.gitAsync(["symbolic-ref", "--quiet", "HEAD"], at: destination) == target else {
                        throw AgentError.message("Destination checkout changed branches during the run")
                    }
                    try await repo.gitAsync(["merge", "--ff-only", "--no-edit", commit], at: destination)
                    guard await repo.refAsync(target) == commit else {
                        throw AgentError.message("Target branch changed during publication")
                    }
                    record.checkout = destination.path
                } else {
                    try await repo.gitAsync([
                        "update-ref", "--no-deref", target, commit,
                        originalTarget ?? String(repeating: "0", count: baseline.count),
                    ])
                }
                record.archivedFiles = await AuditArchive.archiveGitChanges(
                    repo: repo, paths: record.paths, initialTree: initialTree, candidateTree: candidateTree, branch: branch,
                    store: store)
                record.outcome = .committed
                try store.own(branch: branch, commit: commit)
            }
        }
        // A retry can finish a failed push or PR without manufacturing a new commit.
        var remoteChanges = record.outcome == .committed
        if record.outcome == .noCandidate, let commit = await repo.refAsync(target) {
            if config.workspace.delivery == .git && config.git.action == .push { remoteChanges = true }
            if config.workspace.delivery == .git && config.git.action == .pr {
                // Compare trees without rendering a potentially large diff or invoking diff drivers.
                remoteChanges =
                    try await repo.gitAsync(["rev-parse", base + "^{tree}"])
                    != repo.gitAsync(["rev-parse", commit + "^{tree}"])
            }
        }
        if config.workspace.delivery == .git, [.push, .pr].contains(config.git.action),
            let commit = await repo.refAsync(target), remoteChanges
        {
            record.commit = commit
            record.outcome = .committed
            try store.save(record)
            _ = try remaining()
            let pushed = try await commands.runAsync(
                "/usr/bin/env", ["git", "-c", "core.hooksPath=/dev/null", "push", "--", "origin", target + ":" + target],
                cwd: repo.root, timeout: try remaining(), environment: ["GIT_TERMINAL_PROMPT": "0"])
            _ = try remaining()
            guard pushed.status == 0 else { throw AgentError.message("Push failed: \(pushed.output)") }
            record.outcome = .pushed
            try store.save(record)
            if config.git.action == .pr {
                let body = store.directory.appendingPathComponent("pr-" + record.id + ".md")
                defer { try? FileManager.default.removeItem(at: body) }
                let summary = Planner.summary(from: record.task ?? "", prefix: agent.executableName)
                try Data(
                    "\(summary)\n\nAutomated change by \(agent.name).\n\nVerification: \(record.checks.count) checks passed.\n"
                        .utf8
                ).write(to: body, options: .atomic)
                record.pullRequest = try await pullRequests.publish(
                    repository: repo, branch: branch, base: config.git.base!,
                    title: agent.name + ": " + String(summary.prefix(100)), bodyFile: body, forge: config.git.forge,
                    timeout: try remaining())
                _ = try remaining()
                record.outcome = .prOpened
            }
        }
    }

    func cleanup() async {
        for directory in worktrees.reversed() {
            do {
                if [.cancelled, .timedOut].contains(record.outcome) {
                    // Plain remove also protects ignored and untracked partial output.
                    try await repo.gitAsync(["worktree", "remove", directory.path])
                } else {
                    try await repo.removeDisposableWorktreeAsync(at: directory)
                }
            } catch {
                record.terminal = true
                record.detail = (record.detail.map { $0 + "\n" } ?? "") + "Cleanup failed; inspect \(directory.path): \(error)"
            }
        }
    }
}
