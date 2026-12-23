import Foundation

/// Abstraction over remote forge CLIs (GitHub `gh`, GitLab `glab`, or custom integrations).
public protocol PullRequestProvider: Sendable {
    func check(repository: Workspace, timeout: TimeInterval) async throws
    func publish(
        repository: Workspace, branch: String, base: String, title: String, bodyFile: URL, timeout: TimeInterval
    ) async throws -> String
}

/// Multi-forge pull/merge request facade supporting GitHub (`gh`), GitLab (`glab`), and custom providers.
struct PullRequests: Sendable {
    var command: (@Sendable ([String], URL, TimeInterval) async throws -> CommandResult)?
    var provider: (any PullRequestProvider)?

    static func resolveForgeAsync(_ configured: GitForge, repository: Workspace, remote: String = "origin") async -> GitForge {
        guard configured == .auto else { return configured }
        if let remoteURL = try? await repository.gitAsync(["remote", "get-url", "--", remote]),
            remoteURL.lowercased().contains("gitlab")
        {
            return .gitlab
        }
        return .github
    }

    /// Parses an HTTPS/SSH/SCP-style Git remote URL into `[HOST]/OWNER/REPO` (or `HOST/GROUP/.../REPO` for GitLab)
    /// for `--repo` selection when publishing against a non-`origin` remote.
    /// `--repo` value for the forge CLI. `gh` accepts `HOST/OWNER/REPO`, but `glab` reads a leading segment as a
    /// group on gitlab.com unless that host is already configured in glab, so GitLab gets an unambiguous HTTPS URL.
    static func forgeRepositoryArgument(slug: String, forge: GitForge) -> String { forge == .gitlab ? "https://" + slug : slug }

    static func forgeRepositorySlug(from remoteURL: String, forge: GitForge) -> String? {
        let trimmed = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            !trimmed.unicodeScalars.contains(where: {
                CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
            })
        else { return nil }

        let host: String
        let rawPath: String
        if trimmed.contains("://") {
            guard let components = URLComponents(string: trimmed), let scheme = components.scheme?.lowercased(),
                ["https", "http", "ssh"].contains(scheme), let parsedHost = components.host, !parsedHost.isEmpty,
                components.port == nil, components.query == nil, components.fragment == nil
            else { return nil }
            host = parsedHost
            rawPath = components.path
        } else if let atIndex = trimmed.firstIndex(of: "@"), let colonIndex = trimmed.firstIndex(of: ":"), atIndex < colonIndex
        {
            host = String(trimmed[trimmed.index(after: atIndex)..<colonIndex])
            rawPath = String(trimmed[trimmed.index(after: colonIndex)...])
            guard !host.isEmpty, !host.contains("/") else { return nil }
        } else {
            return nil
        }

        var path = rawPath
        while path.hasPrefix("/") { path.removeFirst() }
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(".git") { path.removeLast(4) }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        let validCount = forge == .gitlab ? segments.count >= 2 : segments.count == 2
        guard validCount else { return nil }
        return "\(host)/\(segments.joined(separator: "/"))"
    }

    private func runCLI(
        executable: String, environment: [String: String], arguments: [String], repository: Workspace, timeout: TimeInterval
    ) async throws -> String {
        if ExecutionContext.isCancellationRequested { throw AgentError.cancelled }
        guard timeout > 0 else { throw AgentError.timedOut }
        let result: CommandResult
        if let command {
            result = try await command(arguments, repository.root, timeout)
        } else {
            result = try await CommandRunner().runAsync(
                "/usr/bin/env", [executable] + arguments, cwd: repository.root, timeout: timeout, environment: environment)
        }
        if result.timedOut { throw AgentError.timedOut }
        guard result.status == 0, !result.outputTruncated, result.outputIsUTF8 else {
            throw AgentError.message("\(executable) CLI failed: \(result.output)")
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func check(repository: Workspace, forge: GitForge = .auto, remote: String = "origin", timeout: TimeInterval) async throws {
        if let provider {
            try await provider.check(repository: repository, timeout: timeout)
            return
        }
        switch await Self.resolveForgeAsync(forge, repository: repository, remote: remote) {
        case .gitlab:
            _ = try await runCLI(
                executable: "glab", environment: ["GIT_TERMINAL_PROMPT": "0", "NO_PROMPT": "1"], arguments: ["auth", "status"],
                repository: repository, timeout: timeout)
        case .github, .auto:
            _ = try await runCLI(
                executable: "gh", environment: ["GH_PROMPT_DISABLED": "1", "GIT_TERMINAL_PROMPT": "0"],
                arguments: ["auth", "status"], repository: repository, timeout: timeout)
        }
    }

    func publish(
        repository: Workspace, branch: String, base: String, title: String, bodyFile: URL, forge: GitForge = .auto,
        remote: String = "origin", timeout: TimeInterval
    ) async throws -> String {
        if let provider {
            return try await provider.publish(
                repository: repository, branch: branch, base: base, title: title, bodyFile: bodyFile, timeout: timeout)
        }
        let resolved = await Self.resolveForgeAsync(forge, repository: repository, remote: remote)
        let repoArgs: [String]
        if remote != "origin", let remoteURL = try? await repository.gitAsync(["remote", "get-url", "--", remote]),
            let slug = Self.forgeRepositorySlug(from: remoteURL, forge: resolved)
        {
            repoArgs = ["--repo", Self.forgeRepositoryArgument(slug: slug, forge: resolved)]
        } else {
            repoArgs = []
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let url: String
        switch resolved {
        case .gitlab:
            let env = ["GIT_TERMINAL_PROMPT": "0", "NO_PROMPT": "1"]
            let output = try await runCLI(
                executable: "glab", environment: env,
                arguments: ["mr", "list"] + repoArgs + [
                    "--source-branch", branch, "--target-branch", base, "--output", "json",
                ], repository: repository, timeout: timeout)
            struct ExistingMR: Decodable { let web_url: String }
            let existing = (try? JSONDecoder().decode([ExistingMR].self, from: Data(output.utf8))) ?? []
            if let first = existing.first {
                url = first.web_url
            } else {
                let description = (try? String(contentsOf: bodyFile, encoding: .utf8)) ?? title
                let created = try await runCLI(
                    executable: "glab", environment: env,
                    arguments: ["mr", "create"] + repoArgs + [
                        "--source-branch", branch, "--target-branch", base, "--title", title, "--description", description,
                        "--yes",
                    ], repository: repository, timeout: deadline - ProcessInfo.processInfo.systemUptime)
                url = Self.extractHTTPSURL(from: created) ?? created
            }
        case .github, .auto:
            let env = ["GH_PROMPT_DISABLED": "1", "GIT_TERMINAL_PROMPT": "0"]
            let output = try await runCLI(
                executable: "gh", environment: env,
                arguments: ["pr", "list"] + repoArgs + [
                    "--state", "open", "--head", branch, "--base", base, "--json", "url", "--limit", "1",
                ], repository: repository, timeout: timeout)
            struct ExistingPR: Decodable { let url: String }
            let existing = try JSONDecoder().decode([ExistingPR].self, from: Data(output.utf8))
            if let first = existing.first {
                url = first.url
            } else {
                url = try await runCLI(
                    executable: "gh", environment: env,
                    arguments: ["pr", "create"] + repoArgs + [
                        "--head", branch, "--base", base, "--title", title, "--body-file", bodyFile.path,
                    ], repository: repository, timeout: deadline - ProcessInfo.processInfo.systemUptime)
            }
        }
        guard let parsed = URL(string: url), parsed.scheme == "https", parsed.host != nil else {
            throw AgentError.message("Forge CLI did not return a pull/merge request URL: \(url)")
        }
        return url
    }

    private static func extractHTTPSURL(from output: String) -> String? {
        for token in output.split(whereSeparator: \.isWhitespace).reversed() {
            let text = String(token)
            if text.hasPrefix("https://"), let parsed = URL(string: text), parsed.host != nil { return text }
        }
        return nil
    }
}
