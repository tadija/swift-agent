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

    static func inventory(_ root: URL, excludingMetadata: Bool = true) throws -> [String: Int] {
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
            if excludingMetadata && [".git", ".build"].contains(url.lastPathComponent) {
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
        configuration: Configuration? = nil, sourceRoot: URL? = nil
    ) throws {
        guard !values.isEmpty else { return }
        let fm = FileManager.default
        let stage = store.directory.resolvingSymlinksInPath().appendingPathComponent("checks-" + UUID().uuidString)
        let isIO = configuration?.mode == .io
        let checkDirectory = isIO ? stage : directory
        defer { if isIO { try? fm.removeItem(at: stage) } }
        if isIO, let config = configuration {
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            for path in [config.inputPath, config.outputPath] {
                let root = path == config.inputPath ? (sourceRoot ?? directory) : directory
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
            emit(baseline ? .baselineCheckFinished : .verificationCheckFinished, record: record)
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
        let input = (sourceRoot ?? workspace).appendingPathComponent(config.inputPath)
        let output = workspace.appendingPathComponent(config.outputPath)
        // Resolve existing parents too, so path overrides cannot traverse a symlink.
        try WorkspaceFiles.validatePath(input, within: sourceRoot ?? workspace)
        try WorkspaceFiles.validatePath(output, within: workspace)
        try WorkspaceFiles.copy(input, to: stage.appendingPathComponent("input"))
        let seedOutput =
            fm.fileExists(atPath: output.path) ? output : (sourceRoot ?? workspace).appendingPathComponent(config.outputPath)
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

    func directIteration(
        repo: Workspace, config: Configuration, harness: any HarnessAdapter, reviewer: (any HarnessAdapter)?, store: StateStore,
        sessionID: String, mission: String, taskPath: String?, deadline: TimeInterval, skipChecks: Bool,
        onProgress: (String) -> Void
    ) throws -> Record {
        let fm = FileManager.default
        let recent = try store.recent(branch: "workspace")
        var record = Record(
            id: UUID().uuidString.lowercased(), sessionID: sessionID, harness: harness.name, repository: repo.root.path,
            branch: "workspace", started: Date(), outcome: "running")
        record.taskPath = taskPath
        record.delivery = .local
        record.mode = config.mode
        record.checkout = repo.root.path
        emit(.iterationStarted, record: record)
        let proposal = store.directory.resolvingSymlinksInPath().appendingPathComponent("proposal-" + record.id)
        let workspace = config.mode == .io ? proposal : repo.root
        func inventory() throws -> [String: Int] {
            try WorkspaceFiles.inventory(workspace, excludingMetadata: config.mode != .io)
        }
        defer { if config.mode == .io { try? fm.removeItem(at: proposal) } }
        func remaining() throws -> TimeInterval { try ExecutionContext.remaining(until: deadline) }
        var phaseStarted = ProcessInfo.processInfo.systemUptime
        func phase(_ value: String) throws {
            try beginPhase(value, record: &record, started: &phaseStarted, store: store, onProgress: onProgress)
        }
        func checks(_ values: [String], baseline: Bool) throws {
            try executeChecks(
                values, at: workspace, baseline: baseline, record: &record, store: store, deadline: deadline,
                configuration: config, sourceRoot: workspace)
        }

        do {
            try phase("Setup")
            if config.mode == .io {
                try fm.createDirectory(at: proposal, withIntermediateDirectories: true)
                for path in [config.inputPath, config.outputPath] {
                    let destination = proposal.appendingPathComponent(path)
                    try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try WorkspaceFiles.validatePath(repo.root.appendingPathComponent(path), within: repo.root)
                    try WorkspaceFiles.copy(repo.root.appendingPathComponent(path), to: destination)
                }
            }
            let before = try inventory()
            let verification = skipChecks ? [] : config.verificationCommands(at: workspace)
            try phase("Baseline")
            try checks(skipChecks ? [] : (config.baseline ?? verification), baseline: true)
            guard try inventory() == before else { throw AgentError.message("Baseline checks modified workspace files") }
            try phase("Harness")
            let response: CommandResult
            do {
                response = try executeHarness(
                    harness, mission: mission, config: config, recent: recent, workspace: workspace, staging: store.directory,
                    timeout: remaining())
            } catch {
                record.outcome =
                    ExecutionContext.isCancellationRequested
                    ? "cancelled" : (config.mode == .io ? "rejected" : "harness_failed")
                throw error
            }
            emit(.harnessFinished, record: record)
            record.task = String(response.output.suffix(8192))
            _ = try remaining()
            guard !response.timedOut else { throw AgentError.timedOut }
            guard response.status == 0 else {
                record.outcome = "harness_failed";
                throw AgentError.message("Harness exited \(response.status)")
            }
            let after = try inventory()
            record.paths = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
            guard record.paths.filter({ !$0.hasSuffix("/") }).count <= config.maxChangedFiles else {
                throw AgentError.message("Change exceeds maxChangedFiles")
            }
            for path in record.paths { try WorkspaceFiles.validateChange(path: path, protectedPaths: config.protectedPaths) }
            try phase("Verification")
            try checks(verification, baseline: false)
            emit(.verificationFinished, record: record)
            guard record.checks.allSatisfy({ $0.status == 0 }) else {
                record.outcome = "verification_failed";
                throw AgentError.message("Required verification failed")
            }
            guard try inventory() == after else { throw AgentError.message("Verification modified the proposed change") }
            if let reviewer, !record.paths.isEmpty || Planner.claimsCompletion(response.output, configuration: config) {
                try phase("Independent review")
                try review(
                    reviewer, record: &record,
                    mission: mission + "\n" + Planner.completionContext(config, templates: agent.templates),
                    workspace: workspace, staging: store.directory, configuration: config, sourceRoot: workspace,
                    changes: "Changed paths: " + record.paths.joined(separator: ", "), deadline: deadline)
                guard try inventory() == after else { throw AgentError.message("Candidate changed during review") }
            }
            _ = try remaining()
            if config.mode == .io, !record.paths.isEmpty {
                let output = repo.root.appendingPathComponent(config.outputPath)
                try WorkspaceFiles.validatePath(output, within: repo.root)
                try WorkspaceFiles.deliver(proposal.appendingPathComponent(config.outputPath), to: output)
            }
            record.outcome = record.paths.isEmpty ? "no_candidate" : "changed"
            emit(.deliveryFinished, record: record)
            if Planner.claimsCompletion(response.output, configuration: config) {
                record.outcome = "completed"
                emit(.missionCompleted, record: record)
            }
        } catch {
            if record.outcome == "running" {
                let reason = String(describing: error);
                record.outcome = ["cancelled", "timed_out"].contains(reason) ? reason : "rejected"
            }
            record.detail = String(describing: error)
        }
        record.finishPhase(started: phaseStarted)
        record.phase = nil
        record.finished = Date()
        try store.save(record)
        return record
    }
}

extension WorkspaceFiles {
    static func validateRelativeDirectory(_ path: String) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
            components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" })
        else { throw AgentError.message("Path must be a relative workspace directory without empty, . or .. components") }
    }

}
