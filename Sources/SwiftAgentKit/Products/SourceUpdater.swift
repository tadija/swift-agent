import Foundation
#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

/// Explicit trust in a source repository whose build scripts will execute locally.
public struct SourceUpdateConfiguration: Sendable {
    public let repository: String
    public let reference: String

    /// Defaults to the main branch. A branch, tag or commit is accepted.
    public init(repository: String, reference: String = "main") throws {
        guard let url = URL(string: repository), ["https", "ssh", "file"].contains(url.scheme ?? ""),
            (url.isFileURL ? url.path.hasPrefix("/") : url.host?.isEmpty == false),
            !repository.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw AgentError.message("Update repository must be an absolute https, ssh or file URL") }
        guard !reference.isEmpty, !reference.hasPrefix("-"),
            !reference.unicodeScalars.contains(where: {
                CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
            })
        else {
            throw AgentError.message(
                "Update reference must be a nonempty branch, tag or commit without whitespace or a leading hyphen")
        }
        self.repository = repository
        self.reference = reference
    }
}

/// Build and atomically install a trusted source product.
public struct SourceUpdater {
    public let configuration: SourceUpdateConfiguration
    public let agent: AgentDefinition

    public init(configuration: SourceUpdateConfiguration, agent: AgentDefinition) {
        self.configuration = configuration
        self.agent = agent
    }

    public func update(executable: URL, onProgress: (String) -> Void = { _ in }) throws {
        let runner = CommandRunner()
        try update(executable: executable, onProgress: onProgress) { args, cwd in try runner.run("/usr/bin/env", args, cwd: cwd)
        }
    }

    /// Async variant of `update(executable:onProgress:)` using non-blocking subprocess execution.
    public func updateAsync(executable: URL, onProgress: (String) -> Void = { _ in }) async throws {
        let runner = CommandRunner()
        try await updateAsync(executable: executable, onProgress: onProgress) { args, cwd in
            try await runner.runAsync("/usr/bin/env", args, cwd: cwd)
        }
    }

    private struct PreparedTarget {
        let destination: URL
        let parent: URL
        let path: String
        let permissions: Int
        let fileNumber: NSNumber?
        let systemNumber: NSNumber?
    }

    private func prepareTarget(executable: URL) throws -> PreparedTarget {
        let files = FileManager.default
        let destination = executable.resolvingSymlinksInPath().standardizedFileURL
        let parent = destination.deletingLastPathComponent()
        let path = destination.path
        // Known managed stores must be updated through their package manager, including symlink targets.
        guard
            ![
                "/opt/homebrew/", "/usr/local/Cellar/", "/usr/local/Caskroom/", "/nix/", "/snap/", "/usr/bin/", "/bin/",
                "/usr/sbin/", "/sbin/", "/opt/local/",
            ].contains(where: path.hasPrefix), !path.contains("/.build/"), !path.contains("/Cellar/"),
            !path.contains("/Caskroom/")
        else { throw AgentError.message("Use the installation's package manager or installer to update \(path)") }
        let original = try files.attributesOfItem(atPath: path)
        guard original[.type] as? FileAttributeType == .typeRegular, let permissions = original[.posixPermissions] as? NSNumber,
            permissions.intValue & 0o111 != 0, permissions.intValue & 0o6000 == 0
        else { throw AgentError.message("Update destination must be an ordinary executable without setuid/setgid permissions") }
        guard files.isWritableFile(atPath: parent.path) else {
            throw AgentError.message(
                "Cannot write installation directory \(parent.path); use its installer (no privileges are elevated)")
        }
        return PreparedTarget(
            destination: destination, parent: parent, path: path, permissions: permissions.intValue & 0o777,
            fileNumber: original[.systemFileNumber] as? NSNumber, systemNumber: original[.systemNumber] as? NSNumber)
    }

    private func acquireLock(for target: PreparedTarget) throws -> Int32 {
        // Keep this inode permanently: unlinking a flock file would permit two independent locks.
        let lockPath = target.parent.appendingPathComponent(".\(target.destination.lastPathComponent)-update.lock").path
        let lock = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else {
            throw AgentError.message("Cannot open update lock at \(lockPath): \(String(cString: strerror(errno)))")
        }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            throw AgentError.message("Another update is targeting \(target.path); retry after it finishes")
        }
        return lock
    }

    private static func checkCancellation() throws {
        guard !ExecutionContext.isCancellationRequested else { throw AgentError.message("Update cancelled") }
    }

    private static func verifyOutput(_ result: CommandResult, arguments: [String]) throws -> String {
        try checkCancellation()
        guard result.status == 0, !result.timedOut else {
            throw AgentError.message("Update failed (\(arguments.prefix(2).joined(separator: " "))):\n\(result.output)")
        }
        guard !result.outputTruncated, result.outputIsUTF8 else {
            throw AgentError.message("Update command output is truncated or not UTF-8")
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func stageBuiltArtifact(buildPath: String, target: PreparedTarget) throws -> URL {
        guard buildPath.hasPrefix("/"), !buildPath.contains("\n"), !buildPath.contains("\r") else {
            throw AgentError.message("Swift returned an invalid build directory")
        }
        let files = FileManager.default
        let artifact = URL(fileURLWithPath: buildPath).appendingPathComponent(agent.executableName)
        let attributes = try files.attributesOfItem(atPath: artifact.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular, files.isExecutableFile(atPath: artifact.path),
            (attributes[.size] as? NSNumber)?.intValue ?? 0 > 0
        else { throw AgentError.message("Build did not produce a regular executable for \(agent.executableName)") }
        let staged = target.parent.appendingPathComponent(".\(agent.executableName)-update-" + UUID().uuidString)
        try files.copyItem(at: artifact, to: staged)
        try files.setAttributes([.posixPermissions: target.permissions], ofItemAtPath: staged.path)
        return staged
    }

    private func verifyAndReplace(
        version: String, revision: String, staged: URL, target: PreparedTarget, replace: (String, String) -> Int32,
        onProgress: (String) -> Void
    ) throws {
        let prefix = agent.name + " "
        guard version.hasPrefix(prefix), version.count > prefix.count, !version.contains("\n"), !version.contains("\r") else {
            throw AgentError.message("Built executable did not report a \(agent.name) version")
        }
        try Self.checkCancellation()
        let current = try FileManager.default.attributesOfItem(atPath: target.path)
        guard current[.systemFileNumber] as? NSNumber == target.fileNumber,
            current[.systemNumber] as? NSNumber == target.systemNumber, current[.type] as? FileAttributeType == .typeRegular
        else { throw AgentError.message("Installation changed during update; retry using its installer") }
        // Same-filesystem rename preserves the existing executable on failure, even on Linux.
        guard replace(staged.path, target.path) == 0 else {
            throw AgentError.message("Cannot replace \(target.path): \(String(cString: strerror(errno)))")
        }
        onProgress("Installed \(version) (source \(revision)) at \(target.path)")
    }

    private func createStagingDirectory() throws -> (temporary: URL, source: URL) {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("swag-update-" + UUID().uuidString)
        try FileManager.default.createDirectory(
            at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return (temporary, temporary.appendingPathComponent("source"))
    }

    private func cloneArguments(to source: URL) -> [String] {
        ["git", "clone", "--no-checkout", "--", configuration.repository, source.path]
    }
    private var fetchArguments: [String] { ["git", "fetch", "--", "origin", configuration.reference] }
    private static let resolveRevisionArguments = ["git", "rev-parse", "--verify", "--end-of-options", "FETCH_HEAD^{commit}"]
    private var buildArguments: [String] { ["swift", "build", "-c", "release", "--product", agent.executableName] }
    private static let binPathArguments = ["swift", "build", "-c", "release", "--show-bin-path"]

    private static func validateRevision(_ revision: String) throws {
        guard revision.range(of: "^[0-9a-f]{40}([0-9a-f]{24})?$", options: .regularExpression) != nil else {
            throw AgentError.message("Git returned an invalid source revision")
        }
    }

    // Process seam keeps failure and filesystem tests deterministic without network access.
    func update(
        executable: URL, onProgress: (String) -> Void = { _ in }, replace: (String, String) -> Int32 = { rename($0, $1) },
        run: ([String], URL) throws -> CommandResult
    ) throws {
        let target = try prepareTarget(executable: executable)
        let lock = try acquireLock(for: target)
        defer {
            _ = flock(lock, LOCK_UN)
            close(lock)
        }
        let (temporary, source) = try createStagingDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        func checked(_ arguments: [String], at directory: URL) throws -> String {
            try Self.checkCancellation()
            return try Self.verifyOutput(try run(arguments, directory), arguments: arguments)
        }
        onProgress("Fetching \(agent.name) source (\(configuration.reference))…")
        _ = try checked(cloneArguments(to: source), at: temporary)
        // Fetch the configured ref explicitly; non-default branches must not depend on local tracking refs.
        _ = try checked(fetchArguments, at: source)
        // Resolve exactly what was fetched; the clone's local branches and tags are never consulted.
        let revision = try checked(Self.resolveRevisionArguments, at: source)
        try Self.validateRevision(revision)
        _ = try checked(["git", "checkout", "--detach", revision], at: source)
        onProgress("Building release product \(agent.executableName)…")
        _ = try checked(buildArguments, at: source)
        let buildPath = try checked(Self.binPathArguments, at: source)
        let staged = try stageBuiltArtifact(buildPath: buildPath, target: target)
        defer { try? FileManager.default.removeItem(at: staged) }
        let version = try checked([staged.path, "--version"], at: temporary)
        try verifyAndReplace(
            version: version, revision: revision, staged: staged, target: target, replace: replace, onProgress: onProgress)
    }

    func updateAsync(
        executable: URL, onProgress: (String) -> Void = { _ in }, replace: (String, String) -> Int32 = { rename($0, $1) },
        run: ([String], URL) async throws -> CommandResult
    ) async throws {
        let target = try prepareTarget(executable: executable)
        let lock = try acquireLock(for: target)
        defer {
            _ = flock(lock, LOCK_UN)
            close(lock)
        }
        let (temporary, source) = try createStagingDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        func checked(_ arguments: [String], at directory: URL) async throws -> String {
            try Self.checkCancellation()
            return try Self.verifyOutput(try await run(arguments, directory), arguments: arguments)
        }
        onProgress("Fetching \(agent.name) source (\(configuration.reference))…")
        _ = try await checked(cloneArguments(to: source), at: temporary)
        _ = try await checked(fetchArguments, at: source)
        let revision = try await checked(Self.resolveRevisionArguments, at: source)
        try Self.validateRevision(revision)
        _ = try await checked(["git", "checkout", "--detach", revision], at: source)
        onProgress("Building release product \(agent.executableName)…")
        _ = try await checked(buildArguments, at: source)
        let buildPath = try await checked(Self.binPathArguments, at: source)
        let staged = try stageBuiltArtifact(buildPath: buildPath, target: target)
        defer { try? FileManager.default.removeItem(at: staged) }
        let version = try await checked([staged.path, "--version"], at: temporary)
        try verifyAndReplace(
            version: version, revision: revision, staged: staged, target: target, replace: replace, onProgress: onProgress)
    }
}
