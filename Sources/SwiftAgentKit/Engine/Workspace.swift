import Foundation
#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

/// Lightweight filesystem support; ordinary workspaces deliberately have no rollback layer.
enum WorkspaceFiles {
    /// Validate a workspace-relative edit before native writes or final delivery.
    static func validateChange(path: String, protectedPaths: [String]) throws {
        for pattern in protectedPaths where fnmatch(pattern, path, 0) == 0 {
            throw AgentError.message("Configured protected path: " + path)
        }

        // Ignore leading "./"; nested .git directories are ordinary project files.
        let components = path.split(separator: "/").filter { $0 != "." }
        let rootEntry = components.first?.lowercased()
        if rootEntry == ".git" { throw AgentError.message("Git metadata path: " + path) }
    }

    /// Resolve conventional workspace directories without depending on filesystem case rules.
    static func conventionalDirectory(_ name: String, in root: URL) throws -> URL {
        let matches = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { url in
            let filename = url.lastPathComponent.lowercased()
            return filename == name || filename == "." + name
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard matches.count <= 1 else {
            throw AgentError.message(
                "Ambiguous workspace \(name) directory: " + matches.map(\.lastPathComponent).joined(separator: ", ")
                    + ". Keep one variant or select an explicit path.")
        }
        let directory = root.appendingPathComponent(matches.first?.lastPathComponent ?? name)
        try validatePath(directory, within: root)
        if FileManager.default.fileExists(atPath: directory.path) {
            guard try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw AgentError.message("Workspace \(name) path must be a directory: " + directory.path)
            }
        }
        return directory
    }

    /// A detached filesystem copy: reviewer mutations are never used for delivery.
    static func copyForReview(_ source: URL, to target: URL) throws {
        let source = source.standardizedFileURL.resolvingSymlinksInPath()
        let fm = FileManager.default
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        guard
            let entries = fm.enumerator(
                at: source, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
        else { return }
        for case let url as URL in entries {
            if [".git", ".build"].contains(url.lastPathComponent) {
                entries.skipDescendants();
                continue
            }
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true else {
                entries.skipDescendants();
                continue
            }
            let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
            let relative = String(canonical.path.dropFirst(source.path.count + 1))
            let destination = target.appendingPathComponent(relative)
            if values.isDirectory == true {
                try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            } else if values.isRegularFile == true {
                try fm.copyItem(at: url, to: destination)
            }
        }
    }

    static func validatePath(_ path: URL, within root: URL? = nil) throws {
        let base = root ?? path.deletingLastPathComponent()
        var current = base
        for component in path.standardizedFileURL.pathComponents.dropFirst(base.standardizedFileURL.pathComponents.count) {
            current.appendPathComponent(component)
            if let attributes = try? FileManager.default.attributesOfItem(atPath: current.path),
                attributes[.type] as? FileAttributeType == .typeSymbolicLink
            {
                throw AgentError.message("IO paths must not traverse symlinks: " + path.path)
            }
        }
    }

    static let defaultInventoryExclusions: Set<String> = [".git", ".build", ".swiftpm", "node_modules", "DerivedData"]

    static func inventory(_ root: URL, excludingMetadata: Bool = true, extraExclusions: [String] = []) throws -> [String: Int] {
        let fm = FileManager.default
        if !excludingMetadata, (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw AgentError.message("IO paths must be real directories")
        }
        let root = root.standardizedFileURL.resolvingSymlinksInPath()
        guard fm.fileExists(atPath: root.path) else { return [:] }
        var result: [String: Int] = [:]
        if !excludingMetadata {
            let values = try root.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard values.isSymbolicLink != true, values.isDirectory == true else {
                throw AgentError.message("IO paths must be real directories")
            }
            result["./"] = 0
        }
        guard
            let entries = fm.enumerator(
                at: root, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey], options: [])
        else { return result }
        for case let url as URL in entries {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey])
            let path = String(url.path.dropFirst(root.path.count + 1))
            if excludingMetadata && Self.defaultInventoryExclusions.contains(url.lastPathComponent) {
                entries.skipDescendants();
                continue
            }
            if values.isSymbolicLink == true {
                guard excludingMetadata else { throw AgentError.message("Symlinks are unsupported in IO material: \(path)") }
                result[path] = try fm.destinationOfSymbolicLink(atPath: url.path).hashValue
                continue
            }
            let canonical = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard canonical.hasPrefix(root.path + "/") else { throw AgentError.message("File enumeration escaped workspace") }
            let relative = String(canonical.dropFirst(root.path.count + 1))
            if excludingMetadata,
                extraExclusions.contains(where: { pattern in
                    fnmatch(pattern, url.lastPathComponent, 0) == 0 || fnmatch(pattern, relative, 0) == 0
                })
            {
                entries.skipDescendants();
                continue
            }
            if values.isRegularFile == true {
                var hasher = Hasher()
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                while let chunk = try handle.read(upToCount: 65536), !chunk.isEmpty { hasher.combine(chunk) }
                hasher.combine((try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue)
                result[relative] = hasher.finalize()
            } else if values.isDirectory == true {
                if !excludingMetadata { result[relative + "/"] = 0 }
            } else {
                throw AgentError.message("Special files are unsupported: \(relative)")
            }
        }
        return result
    }
    static func deliver(_ source: URL, to target: URL) throws {
        let fm = FileManager.default
        try validatePath(target)
        let parent = target.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let candidate = parent.appendingPathComponent(".swag-output-" + UUID().uuidString)
        let previous = parent.appendingPathComponent(".swag-previous-" + UUID().uuidString)
        defer { try? fm.removeItem(at: candidate) }
        try copy(source, to: candidate)
        let existed = fm.fileExists(atPath: target.path)
        if existed { try fm.moveItem(at: target, to: previous) }
        do { try fm.moveItem(at: candidate, to: target) } catch {
            if existed { try? fm.moveItem(at: previous, to: target) }
            throw error
        }
        if existed { try fm.removeItem(at: previous) }
    }
    static func copy(_ source: URL, to target: URL) throws {
        let fm = FileManager.default
        try validatePath(source)
        _ = try inventory(source, excludingMetadata: false)
        if fm.fileExists(atPath: source.path) {
            let values = try source.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw AgentError.message("IO paths must be real directories")
            }
            try fm.copyItem(at: source, to: target)
        } else {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
        }
    }
}

extension Runner {
    func executeChecks(
        _ values: [String], at directory: URL, baseline: Bool, record: inout Record, store: StateStore, deadline: TimeInterval,
        observer: RunObserver, configuration: Configuration? = nil, sourceRoot: URL? = nil
    ) throws {
        guard !values.isEmpty else { return }
        let fm = FileManager.default
        let stage = store.directory.resolvingSymlinksInPath().appendingPathComponent("checks-" + UUID().uuidString)
        let isIO = configuration?.mode == .io
        let checkDirectory = isIO ? stage : directory
        defer { if isIO { try? fm.removeItem(at: stage) } }
        if isIO, let config = configuration {
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            for path in [config.io.inputPath, config.io.outputPath] {
                let root = path == config.io.inputPath ? (sourceRoot ?? directory) : directory
                let source = root.appendingPathComponent(path)
                try WorkspaceFiles.validatePath(source, within: root)
                let destination = stage.appendingPathComponent(path)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try WorkspaceFiles.copy(source, to: destination)
            }
        }
        let before = isIO ? try WorkspaceFiles.inventory(stage, excludingMetadata: false) : [:]
        for command in values {
            let response = try CommandRunner().run(
                "/bin/sh", ["-c", command], cwd: checkDirectory, timeout: ExecutionContext.remaining(until: deadline))
            let check = Check(command: command, status: response.status, output: response.output)
            if baseline { record.baselineChecks.append(check) } else { record.checks.append(check) }
            try store.save(record)
            observer.emit(baseline ? .baselineCheckFinished : .verificationCheckFinished, record: record)
            _ = try ExecutionContext.remaining(until: deadline)
            if response.timedOut { throw AgentError.timedOut }
        }
        if isIO, try WorkspaceFiles.inventory(stage, excludingMetadata: false) != before {
            throw AgentError.message("Checks modified the proposed IO workspace")
        }
    }

    func executeHarness(
        _ harness: any HarnessAdapter, mission: String, config: Configuration, recent: [Record], workspace: URL, staging: URL,
        sourceRoot: URL? = nil, timeout: TimeInterval
    ) throws -> CommandResult {
        let prompt = Planner.prompt(
            mission: mission, instructions: config.instructions, recent: recent, configuration: config,
            templates: agent.templates)
        guard config.mode == .io else { return try harness.run(prompt: prompt, cwd: workspace, timeout: timeout) }
        let fm = FileManager.default
        let stage = staging.resolvingSymlinksInPath().appendingPathComponent("io-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        let input = (sourceRoot ?? workspace).appendingPathComponent(config.io.inputPath)
        let output = workspace.appendingPathComponent(config.io.outputPath)
        // Resolve existing parents too, so path overrides cannot traverse a symlink.
        try WorkspaceFiles.validatePath(input, within: sourceRoot ?? workspace)
        try WorkspaceFiles.validatePath(output, within: workspace)
        try WorkspaceFiles.copy(input, to: stage.appendingPathComponent("input"))
        let seedOutput =
            fm.fileExists(atPath: output.path) ? output : (sourceRoot ?? workspace).appendingPathComponent(config.io.outputPath)
        try WorkspaceFiles.copy(seedOutput, to: stage.appendingPathComponent("output"))
        let original = try WorkspaceFiles.inventory(stage.appendingPathComponent("input"), excludingMetadata: false)
        let response = try harness.run(prompt: prompt, cwd: stage, timeout: timeout)
        guard response.status == 0, !response.timedOut, !ExecutionContext.isCancellationRequested else { return response }
        guard try WorkspaceFiles.inventory(stage.appendingPathComponent("input"), excludingMetadata: false) == original else {
            throw AgentError.message("Harness modified IO input")
        }
        _ = try WorkspaceFiles.inventory(stage.appendingPathComponent("output"), excludingMetadata: false)
        // This workspace is an isolated Git worktree or an ordinary directory's proposal stage.
        try WorkspaceFiles.deliver(stage.appendingPathComponent("output"), to: output)
        return response
    }

    // Ordinary directory backend used by Runner's unified iteration loop.
}

final class DirectIterationBackend: IterationBackend {
    private let repo: Workspace
    private let config: Configuration
    private let store: StateStore
    private let proposal: URL
    private let workspace: URL
    private var before: [String: Int] = [:]
    private var after: [String: Int] = [:]
    let recent: [Record]
    var record: Record

    var harnessWorkspace: URL { workspace }
    var harnessSourceRoot: URL? { nil }
    var checkSourceRoot: URL { workspace }
    var ioRejectionOnError: Bool { config.mode == .io }
    var skipsEmptyCheckPhases: Bool { false }
    var hasReviewCollectionPhase: Bool { false }
    var hasCleanupPhase: Bool { false }

    init(
        repo: Workspace, config: Configuration, harnessName: String, store: StateStore, sessionID: String, taskPath: String?
    ) throws {
        self.repo = repo
        self.config = config
        self.store = store
        recent = try store.recent(branch: "workspace")
        var initialRecord = Record(
            id: UUID().uuidString.lowercased(), sessionID: sessionID, harness: harnessName, repository: repo.root.path,
            branch: "workspace", started: Date(), outcome: "running")
        initialRecord.taskPath = taskPath
        initialRecord.delivery = .local
        initialRecord.mode = config.mode
        initialRecord.checkout = repo.root.path
        record = initialRecord
        proposal = store.directory.resolvingSymlinksInPath().appendingPathComponent("proposal-" + initialRecord.id)
        workspace = config.mode == .io ? proposal : repo.root
    }

    private func inventory() throws -> [String: Int] {
        try WorkspaceFiles.inventory(
            workspace, excludingMetadata: config.mode != .io, extraExclusions: config.inventorySkips ?? [])
    }

    func setup() throws {
        let fm = FileManager.default
        if config.mode == .io {
            try fm.createDirectory(at: proposal, withIntermediateDirectories: true)
            for path in [config.io.inputPath, config.io.outputPath] {
                let destination = proposal.appendingPathComponent(path)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try WorkspaceFiles.validatePath(repo.root.appendingPathComponent(path), within: repo.root)
                try WorkspaceFiles.copy(repo.root.appendingPathComponent(path), to: destination)
            }
        }
        before = try inventory()
    }

    func assertBaselineUnchanged() throws {
        guard try inventory() == before else { throw AgentError.message("Baseline checks modified workspace files") }
    }

    func collectAndValidateCandidate(
        claimingCompletion: Bool, validateGitCandidate: (_ paths: [String], _ worktree: URL, _ baseline: String) throws -> Void
    ) throws -> (paths: [String], hasCandidate: Bool) {
        after = try inventory()
        let paths = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
        guard paths.filter({ !$0.hasSuffix("/") }).count <= config.limits.maxChangedFiles else {
            throw AgentError.message("Change exceeds maxChangedFiles")
        }
        for path in paths { try WorkspaceFiles.validateChange(path: path, protectedPaths: config.protectedPaths) }
        return (paths, !paths.isEmpty || claimingCompletion)
    }

    func prepareVerificationWorkspace() throws -> URL { workspace }

    func assertVerificationUnchanged(at directory: URL, checksPassed: Bool) throws {
        guard checksPassed else {
            record.outcome = "verification_failed"
            throw AgentError.message("Required verification failed")
        }
        guard try inventory() == after else { throw AgentError.message("Verification modified the proposed change") }
    }

    func reviewChanges(at verificationDirectory: URL) throws -> String {
        "Changed paths: " + record.paths.joined(separator: ", ")
    }

    func assertReviewUnchanged(verificationDirectory: URL) throws {
        guard try inventory() == after else { throw AgentError.message("Candidate changed during review") }
    }

    func publish(
        response: CommandResult, hasCandidate: Bool, deadline: TimeInterval, beginPublication: () throws -> Void
    ) throws {
        if config.mode == .io, !record.paths.isEmpty {
            let output = repo.root.appendingPathComponent(config.io.outputPath)
            try WorkspaceFiles.validatePath(output, within: repo.root)
            try WorkspaceFiles.deliver(proposal.appendingPathComponent(config.io.outputPath), to: output)
        }
        record.outcome = record.paths.isEmpty ? "no_candidate" : "changed"
    }

    func cleanup() { if config.mode == .io { try? FileManager.default.removeItem(at: proposal) } }
}

extension WorkspaceFiles {
    static func validateRelativeDirectory(_ path: String) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
            components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" })
        else { throw AgentError.message("Path must be a relative workspace directory without empty, . or .. components") }
    }

}
