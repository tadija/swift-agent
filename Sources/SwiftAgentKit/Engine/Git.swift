import Foundation

/// A directory workspace, with optional Git capabilities discovered at initialization.
public struct Workspace: Sendable {
    public let isGit: Bool
    public let root: URL
    public let commonDirectory: URL
    let commands: CommandRunner

    struct DiscoveryStep: Equatable {
        let arguments: [String]
        let cwd: URL
        let environment: [String: String]
        let cancellable: Bool
    }

    /// Shared discovery state machine for both synchronous `init(at:)` and non-blocking `open(at:)`.
    struct DiscoverySession {
        enum Transition {
            case next(DiscoveryStep)
            case finish(Workspace)
        }

        private enum Phase {
            case probe
            case toplevel
            case commonDir(root: URL)
            case verifyHead(workspace: Workspace)
        }

        let directory: URL
        let commands: CommandRunner
        private var phase: Phase = .probe

        init(directory: URL, commands: CommandRunner = CommandRunner()) {
            self.directory = directory
            self.commands = commands
        }

        var initialStep: DiscoveryStep { step(for: .probe) }

        private func step(for phase: Phase) -> DiscoveryStep {
            switch phase {
            case .probe:
                DiscoveryStep(
                    arguments: ["git", "rev-parse", "--is-inside-work-tree"], cwd: directory, environment: [:],
                    cancellable: true)
            case .toplevel:
                DiscoveryStep(
                    arguments: ["git", "rev-parse", "--show-toplevel"], cwd: directory, environment: [:], cancellable: true)
            case .commonDir:
                DiscoveryStep(
                    arguments: ["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], cwd: directory,
                    environment: [:], cancellable: true)
            case .verifyHead(let workspace):
                DiscoveryStep(
                    arguments: Workspace.gitArguments(["rev-parse", "--verify", "HEAD^{commit}"]), cwd: workspace.root,
                    environment: Workspace.gitEnvironment([:]), cancellable: false)
            }
        }

        mutating func advance(with result: CommandResult) throws -> Transition {
            switch phase {
            case .probe:
                let isGit = result.status == 0 && result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
                if !isGit {
                    let resolved = try Workspace.resolveNonGitDirectory(directory)
                    return .finish(
                        Workspace(
                            isGit: false, root: resolved.root, commonDirectory: resolved.commonDirectory, commands: commands))
                }
                phase = .toplevel
                return .next(step(for: phase))
            case .toplevel:
                let rootPath = try Workspace.decodeGitDiscoveryOutput(result)
                let root = URL(fileURLWithPath: rootPath).standardizedFileURL.resolvingSymlinksInPath()
                phase = .commonDir(root: root)
                return .next(step(for: phase))
            case .commonDir(let root):
                let commonPath = try Workspace.decodeGitDiscoveryOutput(result)
                let commonDirectory = URL(fileURLWithPath: commonPath).standardizedFileURL.resolvingSymlinksInPath()
                let workspace = Workspace(isGit: true, root: root, commonDirectory: commonDirectory, commands: commands)
                phase = .verifyHead(workspace: workspace)
                return .next(step(for: phase))
            case .verifyHead(let workspace):
                _ = try Workspace.validateGitOutput(result, args: ["rev-parse", "--verify", "HEAD^{commit}"])
                return .finish(workspace)
            }
        }
    }

    public init(at directory: URL, commands: CommandRunner = CommandRunner()) throws {
        var session = DiscoverySession(directory: directory, commands: commands)
        var step = session.initialStep
        while true {
            let result = try commands.run(
                "/usr/bin/env", step.arguments, cwd: step.cwd, environment: step.environment, cancellable: step.cancellable)
            switch try session.advance(with: result) {
            case .next(let nextStep): step = nextStep
            case .finish(let workspace):
                self = workspace
                return
            }
        }
    }

    private init(isGit: Bool, root: URL, commonDirectory: URL, commands: CommandRunner) {
        self.isGit = isGit
        self.root = root
        self.commonDirectory = commonDirectory
        self.commands = commands
    }

    /// Asynchronously discover a workspace without blocking the Swift concurrency cooperative thread pool.
    public static func open(at directory: URL, commands: CommandRunner = CommandRunner()) async throws -> Workspace {
        var session = DiscoverySession(directory: directory, commands: commands)
        var step = session.initialStep
        while true {
            let result = try await commands.runAsync(
                "/usr/bin/env", step.arguments, cwd: step.cwd, environment: step.environment, cancellable: step.cancellable)
            switch try session.advance(with: result) {
            case .next(let nextStep): step = nextStep
            case .finish(let workspace): return workspace
            }
        }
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

    private static func gitArguments(_ args: [String]) -> [String] { ["git", "-c", "core.hooksPath=/dev/null"] + args }

    private static func gitEnvironment(_ environment: [String: String]) -> [String: String] {
        environment.merging(["GIT_TERMINAL_PROMPT": "0", "GIT_NO_REPLACE_OBJECTS": "1"]) { _, required in required }
    }

    private static func validateGitOutput(_ result: CommandResult, args: [String]) throws -> String {
        guard result.status == 0 else { throw AgentError.message("git \(args.first ?? ""): \(result.output)") }
        guard !result.outputTruncated, result.outputIsUTF8 else {
            throw AgentError.message("Git output exceeds the 1 MiB limit or is not valid UTF-8")
        }
        return result.stdout.trimmingCharacters(in: .newlines)
    }

    @discardableResult public func git(
        _ args: [String], at cwd: URL? = nil, environment: [String: String] = [:]
    ) throws -> String {
        let result = try commands.run(
            "/usr/bin/env", Self.gitArguments(args), cwd: cwd ?? root, environment: Self.gitEnvironment(environment),
            cancellable: false)
        return try Self.validateGitOutput(result, args: args)
    }

    @discardableResult public func gitAsync(
        _ args: [String], at cwd: URL? = nil, environment: [String: String] = [:]
    ) async throws -> String {
        let result = try await commands.runAsync(
            "/usr/bin/env", Self.gitArguments(args), cwd: cwd ?? root, environment: Self.gitEnvironment(environment),
            cancellable: false)
        return try Self.validateGitOutput(result, args: args)
    }

    func refAsync(_ name: String) async -> String? { try? await gitAsync(["rev-parse", "--verify", name + "^{commit}"]) }
    func isAncestorAsync(_ ancestor: String, _ descendant: String) async -> Bool {
        (try? await commands.runAsync(
            "/usr/bin/env", ["git", "merge-base", "--is-ancestor", ancestor, descendant], cwd: root,
            environment: ["GIT_NO_REPLACE_OBJECTS": "1"]
        ).status) == 0
    }

    private static func removeUnregisteredWorktreeRemainder(at directory: URL, fields: [Substring], originalError: Error) throws
    {
        let target = directory.standardizedFileURL.resolvingSymlinksInPath().path
        let registered = fields.contains { field in
            guard field.hasPrefix("worktree ") else { return false }
            return URL(fileURLWithPath: String(field.dropFirst(9))).standardizedFileURL.resolvingSymlinksInPath().path == target
        }
        guard !registered else { throw originalError }
        // Only the caller's disposable checkout may be removed here.
        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
    }

    private static let worktreeListArguments = ["worktree", "list", "--porcelain", "-z"]
    private static let currentBranchArguments = ["symbolic-ref", "--quiet", "--short", "HEAD"]

    private static func worktreeRemoveArguments(for directory: URL) -> [String] {
        ["worktree", "remove", "--force", directory.path]
    }

    private func parseWorktreeFields(_ raw: String?) -> [Substring] {
        raw.map { $0.split(separator: "\0") } ?? [Substring("worktree " + root.path)]
    }

    private static func validateCurrentBranch(_ branch: String?) throws -> String {
        guard let branch, !branch.isEmpty else { throw AgentError.message("Select --branch when running from a detached HEAD") }
        return branch
    }

    /// Git can unregister a worktree even when removing its files fails (for
    /// example, when a compiler cache is written during deletion).
    func removeDisposableWorktree(at directory: URL) throws {
        do { try git(Self.worktreeRemoveArguments(for: directory)) } catch {
            try Self.removeUnregisteredWorktreeRemainder(at: directory, fields: try worktreeFields(), originalError: error)
        }
    }

    func removeDisposableWorktreeAsync(at directory: URL) async throws {
        do { try await gitAsync(Self.worktreeRemoveArguments(for: directory)) } catch {
            try Self.removeUnregisteredWorktreeRemainder(
                at: directory, fields: try await worktreeFieldsAsync(), originalError: error)
        }
    }

    func worktreeFields() throws -> [Substring] { parseWorktreeFields(isGit ? try git(Self.worktreeListArguments) : nil) }
    func worktreeFieldsAsync() async throws -> [Substring] {
        parseWorktreeFields(isGit ? try await gitAsync(Self.worktreeListArguments) : nil)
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
        isGit ? try Self.validateCurrentBranch(try? git(Self.currentBranchArguments)) : "workspace"
    }
    func currentBranchAsync() async throws -> String {
        isGit ? try Self.validateCurrentBranch(try? await gitAsync(Self.currentBranchArguments)) : "workspace"
    }
    func refsAsync() async throws -> String { try await gitAsync(["for-each-ref", "--format=%(refname) %(objectname)"]) }

    /// Captures the tracked and untracked files in `directory` as a Git tree object using a temporary index.
    func snapshotTreeAsync(at directory: URL, baseline: String, index: URL, outputPath: String? = nil) async throws -> String {
        defer { try? FileManager.default.removeItem(at: index) }
        let environment = ["GIT_INDEX_FILE": index.path]
        try await gitAsync(["read-tree", baseline], at: directory, environment: environment)
        // Avoid `git add -- . :(exclude).build`: newer Git rejects explicit exclude pathspecs matching .gitignore.
        try await gitAsync(["add", "--update", "--", "."], at: directory, environment: environment)
        let untracked = try await gitAsync(
            ["ls-files", "--others", "--exclude-standard", "-z", "--", ".", ":(exclude).build"], at: directory,
            environment: environment)
        if !untracked.isEmpty {
            let pathspec = index.deletingLastPathComponent().appendingPathComponent("paths-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: pathspec) }
            try Data(untracked.utf8).write(to: pathspec, options: .atomic)
            try await gitAsync(
                ["--literal-pathspecs", "add", "--all", "--pathspec-file-nul", "--pathspec-from-file=" + pathspec.path],
                at: directory, environment: environment)
        }
        if let outputPath, FileManager.default.fileExists(atPath: directory.appendingPathComponent(outputPath).path) {
            try await gitAsync(
                ["--literal-pathspecs", "add", "--all", "--force", "--", outputPath], at: directory, environment: environment)
        }
        return try await gitAsync(["write-tree"], at: directory, environment: environment)
    }
}
