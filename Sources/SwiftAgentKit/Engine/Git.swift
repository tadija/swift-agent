import Foundation

/// A directory workspace, with optional Git capabilities discovered at initialization.
public struct Workspace: Sendable {
    public let isGit: Bool
    public let root: URL
    public let commonDirectory: URL
    let commands: CommandRunner

    public init(at directory: URL, commands: CommandRunner = CommandRunner()) throws {
        self.commands = commands
        func resolve(_ args: [String]) throws -> String {
            let result = try commands.run("/usr/bin/env", ["git"] + args, cwd: directory)
            return try Self.decodeGitDiscoveryOutput(result)
        }
        let probe = try commands.run("/usr/bin/env", ["git", "rev-parse", "--is-inside-work-tree"], cwd: directory)
        isGit = probe.status == 0 && probe.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
        if !isGit {
            let resolved = try Self.resolveNonGitDirectory(directory)
            root = resolved.root
            commonDirectory = resolved.commonDirectory
            return
        }
        root = URL(fileURLWithPath: try resolve(["rev-parse", "--show-toplevel"])).standardizedFileURL.resolvingSymlinksInPath()
        let common = try resolve(["rev-parse", "--path-format=absolute", "--git-common-dir"])
        commonDirectory = URL(fileURLWithPath: common).standardizedFileURL.resolvingSymlinksInPath()
        _ = try git(["rev-parse", "--verify", "HEAD^{commit}"])
    }

    private init(isGit: Bool, root: URL, commonDirectory: URL, commands: CommandRunner) {
        self.isGit = isGit
        self.root = root
        self.commonDirectory = commonDirectory
        self.commands = commands
    }

    /// Asynchronously discover a workspace without blocking the Swift concurrency cooperative thread pool.
    public static func open(at directory: URL, commands: CommandRunner = CommandRunner()) async throws -> Workspace {
        func resolve(_ args: [String]) async throws -> String {
            let result = try await commands.runAsync("/usr/bin/env", ["git"] + args, cwd: directory)
            return try decodeGitDiscoveryOutput(result)
        }
        let probe = try await commands.runAsync("/usr/bin/env", ["git", "rev-parse", "--is-inside-work-tree"], cwd: directory)
        let isGit = probe.status == 0 && probe.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
        if !isGit {
            let resolved = try resolveNonGitDirectory(directory)
            return Workspace(isGit: false, root: resolved.root, commonDirectory: resolved.commonDirectory, commands: commands)
        }
        let root = URL(fileURLWithPath: try await resolve(["rev-parse", "--show-toplevel"])).standardizedFileURL
            .resolvingSymlinksInPath()
        let common = try await resolve(["rev-parse", "--path-format=absolute", "--git-common-dir"])
        let commonDirectory = URL(fileURLWithPath: common).standardizedFileURL.resolvingSymlinksInPath()
        let workspace = Workspace(isGit: true, root: root, commonDirectory: commonDirectory, commands: commands)
        _ = try await workspace.gitAsync(["rev-parse", "--verify", "HEAD^{commit}"])
        return workspace
    }

    private static func decodeGitDiscoveryOutput(_ result: CommandResult) throws -> String {
        guard result.status == 0 else { throw AgentError.message("Not a supported Git checkout: \(result.output)") }
        guard !result.outputTruncated, result.outputIsUTF8 else {
            throw AgentError.message("Git output exceeds the 1 MiB limit or is not valid UTF-8")
        }
        return result.stdout.hasSuffix("\n") ? String(result.stdout.dropLast()) : result.stdout
    }

    private static func resolveNonGitDirectory(_ directory: URL) throws -> (root: URL, commonDirectory: URL) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw AgentError.message("Workspace must be an existing directory")
        }
        let root = directory.standardizedFileURL.resolvingSymlinksInPath()
        let identity = root.path.utf8.map { String(format: "%02x", $0) }.joined()
        let components = stride(from: 0, to: identity.count, by: 100).map { String(identity.dropFirst($0).prefix(100)) }
        let commonDirectory = components.reduce(
            FileManager.default.temporaryDirectory.appendingPathComponent("swag-workspace-locks")
        ) { $0.appendingPathComponent($1) }
        try FileManager.default.createDirectory(
            at: commonDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return (root, commonDirectory)
    }

    @discardableResult public func git(
        _ args: [String], at cwd: URL? = nil, environment: [String: String] = [:]
    ) throws -> String {
        let result = try commands.run(
            "/usr/bin/env", ["git", "-c", "core.hooksPath=/dev/null"] + args, cwd: cwd ?? root,
            environment: environment.merging(["GIT_TERMINAL_PROMPT": "0", "GIT_NO_REPLACE_OBJECTS": "1"]) { _, required in
                required
            }, cancellable: false)
        guard result.status == 0 else { throw AgentError.message("git \(args.first ?? ""): \(result.output)") }
        guard !result.outputTruncated, result.outputIsUTF8 else {
            throw AgentError.message("Git output exceeds the 1 MiB limit or is not valid UTF-8")
        }
        return result.stdout.trimmingCharacters(in: .newlines)
    }

    @discardableResult public func gitAsync(
        _ args: [String], at cwd: URL? = nil, environment: [String: String] = [:]
    ) async throws -> String {
        let result = try await commands.runAsync(
            "/usr/bin/env", ["git", "-c", "core.hooksPath=/dev/null"] + args, cwd: cwd ?? root,
            environment: environment.merging(["GIT_TERMINAL_PROMPT": "0", "GIT_NO_REPLACE_OBJECTS": "1"]) { _, required in
                required
            }, cancellable: false)
        guard result.status == 0 else { throw AgentError.message("git \(args.first ?? ""): \(result.output)") }
        guard !result.outputTruncated, result.outputIsUTF8 else {
            throw AgentError.message("Git output exceeds the 1 MiB limit or is not valid UTF-8")
        }
        return result.stdout.trimmingCharacters(in: .newlines)
    }

    func refAsync(_ name: String) async -> String? { try? await gitAsync(["rev-parse", "--verify", name + "^{commit}"]) }
    func isAncestorAsync(_ ancestor: String, _ descendant: String) async -> Bool {
        (try? await commands.runAsync(
            "/usr/bin/env", ["git", "merge-base", "--is-ancestor", ancestor, descendant], cwd: root,
            environment: ["GIT_NO_REPLACE_OBJECTS": "1"]
        ).status) == 0
    }
    /// Git can unregister a worktree even when removing its files fails (for
    /// example, when a compiler cache is written during deletion).
    func removeDisposableWorktree(at directory: URL) throws {
        do { try git(["worktree", "remove", "--force", directory.path]) } catch {
            let originalError = error
            let target = directory.standardizedFileURL.resolvingSymlinksInPath().path
            let registered = try worktreeFields().contains { field in
                guard field.hasPrefix("worktree ") else { return false }
                return URL(fileURLWithPath: String(field.dropFirst(9))).standardizedFileURL.resolvingSymlinksInPath().path
                    == target
            }
            guard !registered else { throw originalError }
            // Only the caller's disposable checkout may be removed here.
            if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
        }
    }

    func removeDisposableWorktreeAsync(at directory: URL) async throws {
        do { try await gitAsync(["worktree", "remove", "--force", directory.path]) } catch {
            let originalError = error
            let target = directory.standardizedFileURL.resolvingSymlinksInPath().path
            let registered = try await worktreeFieldsAsync().contains { field in
                guard field.hasPrefix("worktree ") else { return false }
                return URL(fileURLWithPath: String(field.dropFirst(9))).standardizedFileURL.resolvingSymlinksInPath().path
                    == target
            }
            guard !registered else { throw originalError }
            if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
        }
    }

    func worktreeFields() throws -> [Substring] {
        isGit
            ? try git(["worktree", "list", "--porcelain", "-z"]).split(separator: "\0") : [Substring("worktree " + root.path)]
    }
    func worktreeFieldsAsync() async throws -> [Substring] {
        isGit
            ? try await gitAsync(["worktree", "list", "--porcelain", "-z"]).split(separator: "\0")
            : [Substring("worktree " + root.path)]
    }
    func checkoutAsync(for ref: String) async throws -> URL? {
        var directory: URL?
        for field in try await worktreeFieldsAsync() {
            if field.hasPrefix("worktree ") { directory = URL(fileURLWithPath: String(field.dropFirst(9))) }
            if field == "branch " + ref { return directory?.standardizedFileURL.resolvingSymlinksInPath() }
        }
        return nil
    }
    func currentBranch() throws -> String {
        if !isGit { return "workspace" }
        guard let branch = try? git(["symbolic-ref", "--quiet", "--short", "HEAD"]), !branch.isEmpty else {
            throw AgentError.message("Select --branch when running from a detached HEAD")
        }
        return branch
    }
    func currentBranchAsync() async throws -> String {
        if !isGit { return "workspace" }
        guard let branch = try? await gitAsync(["symbolic-ref", "--quiet", "--short", "HEAD"]), !branch.isEmpty else {
            throw AgentError.message("Select --branch when running from a detached HEAD")
        }
        return branch
    }
    func refsAsync() async throws -> String { try await gitAsync(["for-each-ref", "--format=%(refname) %(objectname)"]) }
}
