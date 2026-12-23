import Foundation

/// Resolved working and base branches for a Git delivery run or flow.
struct ResolvedGitBranches: Sendable, Equatable {
    let branch: String?
    let base: String?
}

/// Shared Git branch/base resolution, tree-diff checks, push, and pull-request publication helpers
/// reused by `Runner`, `GitIterationBackend`, and multi-stage flows.
enum GitDelivery {
    static func configuredTargetBranch(branch: String?, delivery: Delivery, agent: AgentDefinition) -> String? {
        if let branch { return branch }
        if delivery != .local, let agentBranch = agent.gitBranch { return agentBranch }
        return nil
    }

    static func targetBranchAsync(
        branch: String?, delivery: Delivery, repository: Workspace, agent: AgentDefinition
    ) async throws -> String {
        if let configured = configuredTargetBranch(branch: branch, delivery: delivery, agent: agent) { return configured }
        return try await repository.currentBranchAsync()
    }

    static func generatedTopicBranch(agent: AgentDefinition, tag: String) -> String {
        // Use a sibling name to avoid collisions with an existing default branch.
        let prefix = (agent.gitBranch ?? agent.executableName).replacingOccurrences(of: "/", with: "-")
        return "\(prefix)-\(tag)-\(UUID().uuidString.lowercased().prefix(8))"
    }

    /// Resolves working and base branches for Git delivery actions and validates forge authentication for PRs.
    static func resolveBranches(
        configuredBranch: String?, configuredBase: String?, delivery: Delivery, requiresDistinctBase: Bool,
        requiresPullRequestCheck: Bool, generatedBranchTag: String?, fallbackToTargetBranch: Bool,
        distinctBranchError: (String?, String) -> String, repository: Workspace, agent: AgentDefinition, forge: GitForge,
        remote: String = "origin", timeout: TimeInterval, pullRequests: PullRequests
    ) async throws -> ResolvedGitBranches {
        var branch = configuredBranch
        var base = configuredBase
        if delivery == .git && repository.isGit && requiresDistinctBase {
            let resolvedBase: String
            if let configuredBase = base {
                resolvedBase = configuredBase
            } else {
                resolvedBase = try await repository.currentBranchAsync()
            }
            _ = try await repository.gitAsync(["check-ref-format", "--branch", resolvedBase])
            base = resolvedBase
            if branch == nil, let generatedBranchTag { branch = generatedTopicBranch(agent: agent, tag: generatedBranchTag) }
            guard let resolvedBranch = branch, resolvedBranch != resolvedBase else {
                throw AgentError.message(distinctBranchError(branch, resolvedBase))
            }
            if requiresPullRequestCheck {
                try await pullRequests.check(repository: repository, forge: forge, remote: remote, timeout: timeout)
            }
        } else if fallbackToTargetBranch {
            branch = try await targetBranchAsync(branch: branch, delivery: delivery, repository: repository, agent: agent)
        }
        return ResolvedGitBranches(branch: branch, base: base)
    }

    /// Returns `true` when two commits point to different Git tree objects.
    static func hasTreeChanges(from baseCommit: String, to headCommit: String, in repository: Workspace) async throws -> Bool {
        try await repository.gitAsync(["rev-parse", baseCommit + "^{tree}"])
            != repository.gitAsync(["rev-parse", headCommit + "^{tree}"])
    }

    /// Returns `true` when both branches exist and point to different Git tree objects.
    static func branchHasTreeChanges(sourceBranch: String, targetBranch: String, in repository: Workspace) async -> Bool {
        guard let sourceSHA = await repository.refAsync("refs/heads/" + sourceBranch),
            let targetSHA = await repository.refAsync("refs/heads/" + targetBranch),
            let sourceTree = try? await repository.gitAsync(["rev-parse", sourceSHA + "^{tree}"]),
            let targetTree = try? await repository.gitAsync(["rev-parse", targetSHA + "^{tree}"])
        else { return false }
        return sourceTree != targetTree
    }

    /// Pushes `branch` to `remote` with repository Git hooks disabled and interactive prompts suppressed.
    static func pushBranch(
        _ branch: String, remote: String = "origin", in repository: Workspace, commands: CommandRunner = CommandRunner(),
        timeout: TimeInterval
    ) async throws {
        guard GitConfiguration.isValidRemoteName(remote) else {
            throw AgentError.message("Push failed: invalid Git remote name '\(remote)'")
        }
        guard (try? await repository.gitAsync(["remote", "get-url", "--", remote])) != nil else {
            throw AgentError.message("Push failed: Git remote '\(remote)' is not configured")
        }
        let targetRef = "refs/heads/" + branch
        let pushed = try await commands.runAsync(
            "/usr/bin/env", ["git", "-c", "core.hooksPath=/dev/null", "push", "--", remote, targetRef + ":" + targetRef],
            cwd: repository.root, timeout: timeout, environment: ["GIT_TERMINAL_PROMPT": "0"])
        if pushed.timedOut { throw AgentError.timedOut }
        if ExecutionContext.isCancellationRequested { throw AgentError.cancelled }
        guard pushed.status == 0 else { throw AgentError.message("Push failed: \(pushed.output)") }
    }

    static func iterationPullRequestBody(summary: String, agentName: String, passedChecks: Int) -> String {
        "\(summary)\n\nAutomated change by \(agentName).\n\nVerification: \(passedChecks) checks passed.\n"
    }

    static func flowPullRequestBody(flowName: String, agentName: String, stages: [FlowStageCheckpoint]) -> String {
        let stageLines = stages.map { "- \($0.name): \($0.iterations) iteration(s)" }.joined(separator: "\n")
        return "Automated flow `\(flowName)` by \(agentName).\n\nStages:\n\(stageLines)\n"
    }

    /// Writes a private `0o600` PR body file in `store.directory`, publishes the PR/MR, and removes the temporary file.
    static func publishPullRequest(
        pullRequests: PullRequests, repository: Workspace, store: StateStore, branch: String, base: String, title: String,
        body: String, bodyFilename: String, forge: GitForge, remote: String = "origin", timeout: TimeInterval
    ) async throws -> String {
        let bodyFile = store.directory.appendingPathComponent(bodyFilename)
        defer { try? FileManager.default.removeItem(at: bodyFile) }
        try PrivateFiles.writeFile(Data(body.utf8), to: bodyFile)
        return try await pullRequests.publish(
            repository: repository, branch: branch, base: base, title: title, bodyFile: bodyFile, forge: forge, remote: remote,
            timeout: timeout)
    }
}
