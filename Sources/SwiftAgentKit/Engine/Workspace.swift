import Foundation

extension URL {
    /// Resolves `path` against this URL treated as a directory. `URL(fileURLWithPath:relativeTo:)` resolves against the
    /// base's *parent* when the base lacks a trailing slash, which swift-corelibs-foundation drops after
    /// `resolvingSymlinksInPath()`, so relative paths silently escaped one level on Linux.
    func resolvingPath(_ path: String) -> URL {
        URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: self.path, isDirectory: true)).standardizedFileURL
    }
}
#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

/// Lightweight filesystem support; ordinary workspaces deliberately have no rollback layer.
enum WorkspaceFiles {
    /// Validate a workspace-relative edit before native writes or final delivery.
    static func validateChange(path: String, protectedPaths: [String]) throws {
        // Ignore leading "./"; nested .git directories are ordinary project files.
        let components = path.split(separator: "/").filter { $0 != "." }
        let normalized = components.joined(separator: "/")
        #if os(macOS)
            let flags = FNM_CASEFOLD
        #else
            let flags: Int32 = 0
        #endif
        for pattern in protectedPaths where fnmatch(pattern, path, flags) == 0 || fnmatch(pattern, normalized, flags) == 0 {
            throw AgentError.message("Configured protected path: " + path)
        }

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

    private static func copyRegularFile(_ source: URL, to destination: URL) throws {
        #if os(macOS)
            if clonefile(source.path, destination.path, 0) == 0 { return }
        #endif
        try FileManager.default.copyItem(at: source, to: destination)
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
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            if [".git", ".build"].contains(url.lastPathComponent) {
                if values.isSymbolicLink != true, values.isDirectory == true { entries.skipDescendants() }
                continue
            }
            guard values.isSymbolicLink != true else { continue }
            let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
            let relative = String(canonical.path.dropFirst(source.path.count + 1))
            let destination = target.appendingPathComponent(relative)
            if values.isDirectory == true {
                try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            } else if values.isRegularFile == true {
                try copyRegularFile(url, to: destination)
            }
        }
    }

    static func validatePath(_ path: URL, within root: URL? = nil) throws {
        let target = path.standardizedFileURL
        let base = (root ?? target.deletingLastPathComponent()).standardizedFileURL
        let baseComponents = base.pathComponents
        let targetComponents = target.pathComponents
        guard targetComponents.starts(with: baseComponents) else {
            throw AgentError.message("Path must remain within workspace: " + path.path)
        }
        var current = base
        for component in targetComponents.dropFirst(baseComponents.count) {
            current.appendPathComponent(component)
            if let attributes = try? FileManager.default.attributesOfItem(atPath: current.path),
                attributes[.type] as? FileAttributeType == .typeSymbolicLink
            {
                throw AgentError.message("IO paths must not traverse symlinks: " + path.path)
            }
        }
    }

    struct FileStatSignature: Equatable, Sendable {
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let mode: UInt16
    }

    struct InventoryCache: Sendable {
        var entries: [String: (stat: FileStatSignature, hash: Int)] = [:]
        var hits: Int = 0
    }

    private static func statSignature(atPath path: String) -> FileStatSignature? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        #if os(Linux)
            let mtimeSec = info.st_mtim.tv_sec
            let mtimeNsec = info.st_mtim.tv_nsec
        #else
            let mtimeSec = info.st_mtimespec.tv_sec
            let mtimeNsec = info.st_mtimespec.tv_nsec
        #endif
        return FileStatSignature(
            inode: UInt64(info.st_ino), size: Int64(info.st_size), mtimeSec: mtimeSec, mtimeNsec: mtimeNsec,
            mode: UInt16(info.st_mode & 0o7777))
    }

    static let defaultInventoryExclusions: Set<String> = [".git", ".build", ".swiftpm", "node_modules", "DerivedData"]

    static func inventory(_ root: URL, excludingMetadata: Bool = true, extraExclusions: [String] = []) throws -> [String: Int] {
        var unused: InventoryCache? = nil
        return try inventory(root, excludingMetadata: excludingMetadata, extraExclusions: extraExclusions, cache: &unused)
    }

    static func inventory(
        _ root: URL, excludingMetadata: Bool = true, extraExclusions: [String] = [], cache: inout InventoryCache?
    ) throws -> [String: Int] {
        let fm = FileManager.default
        if !excludingMetadata, (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw AgentError.message("IO paths must be real directories")
        }
        let root = root.standardizedFileURL.resolvingSymlinksInPath()
        guard fm.fileExists(atPath: root.path) else { return [:] }
        // Only trust cached stat metadata for files strictly older than the racy-file window (2s).
        let safeCacheCutoffSec = Int(Date().timeIntervalSince1970) - 2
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
            if excludingMetadata && Self.defaultInventoryExclusions.contains(url.lastPathComponent) {
                if values.isSymbolicLink != true, values.isDirectory == true { entries.skipDescendants() }
                continue
            }
            if values.isSymbolicLink == true {
                let parentCanonical = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
                let entryPath = parentCanonical.appendingPathComponent(url.lastPathComponent).path
                guard entryPath.hasPrefix(root.path + "/") else {
                    throw AgentError.message("File enumeration escaped workspace")
                }
                let path = String(entryPath.dropFirst(root.path.count + 1))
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
                if values.isDirectory == true { entries.skipDescendants() }
                continue
            }
            if values.isRegularFile == true {
                let signature = statSignature(atPath: url.path)
                if let signature, signature.mtimeSec < safeCacheCutoffSec, let cached = cache?.entries[relative],
                    cached.stat == signature
                {
                    cache?.hits += 1
                    result[relative] = cached.hash
                    continue
                }
                var hasher = Hasher()
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                while let chunk = try handle.read(upToCount: 65536), !chunk.isEmpty { hasher.combine(chunk) }
                hasher.combine((try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue)
                let digest = hasher.finalize()
                result[relative] = digest
                if let signature { cache?.entries[relative] = (signature, digest) }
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
    ) async throws {
        guard !values.isEmpty else { return }
        let fm = FileManager.default
        let stage = store.directory.resolvingSymlinksInPath().appendingPathComponent("checks-" + UUID().uuidString)
        let isIO = configuration?.workspace.mode == .io
        let checkDirectory = isIO ? stage : directory
        defer { if isIO { try? fm.removeItem(at: stage) } }
        if isIO, let config = configuration {
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            for path in [config.io.inputDir, config.io.outputDir] {
                let root = path == config.io.inputDir ? (sourceRoot ?? directory) : directory
                let source = root.appendingPathComponent(path)
                try WorkspaceFiles.validatePath(source, within: root)
                let destination = stage.appendingPathComponent(path)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try WorkspaceFiles.copy(source, to: destination)
            }
        }
        let before = isIO ? try WorkspaceFiles.inventory(stage, excludingMetadata: false) : [:]
        for command in values {
            let wrapped = try Sandbox.wrap(
                executable: "/bin/sh", arguments: ["-c", command], mode: ExecutionContext.sandboxMode,
                workspace: checkDirectory,
                denyNetwork: ExecutionContext.sandboxMode == .strict || ExecutionContext.sandboxMode == .container)
            let scrubEnv = ExecutionContext.sandboxMode == .workspace || ExecutionContext.sandboxMode == .strict
            let response = try await CommandRunner().runAsync(
                wrapped.executable, wrapped.arguments, cwd: checkDirectory,
                timeout: ExecutionContext.remaining(until: deadline), scrubSensitiveEnvironment: scrubEnv)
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
    ) async throws -> CommandResult {
        let prompt = Planner.prompt(
            mission: mission, instructions: config.instructions, recent: recent, configuration: config,
            templates: agent.templates)
        guard config.workspace.mode == .io else {
            return try await harness.run(prompt: prompt, cwd: workspace, timeout: timeout)
        }
        let fm = FileManager.default
        let stage = staging.resolvingSymlinksInPath().appendingPathComponent("io-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        let input = (sourceRoot ?? workspace).appendingPathComponent(config.io.inputDir)
        let output = workspace.appendingPathComponent(config.io.outputDir)
        // Resolve existing parents too, so path overrides cannot traverse a symlink.
        try WorkspaceFiles.validatePath(input, within: sourceRoot ?? workspace)
        try WorkspaceFiles.validatePath(output, within: workspace)
        try WorkspaceFiles.copy(input, to: stage.appendingPathComponent("input"))
        let seedOutput: URL
        if fm.fileExists(atPath: output.path) {
            seedOutput = output
        } else if let sourceRoot {
            seedOutput = sourceRoot.appendingPathComponent(config.io.outputDir)
            try WorkspaceFiles.validatePath(seedOutput, within: sourceRoot)
        } else {
            seedOutput = output
        }
        try WorkspaceFiles.copy(seedOutput, to: stage.appendingPathComponent("output"))
        let original = try WorkspaceFiles.inventory(stage.appendingPathComponent("input"), excludingMetadata: false)
        let response = try await harness.run(prompt: prompt, cwd: stage, timeout: timeout)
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
    static let defaultPerFileSnapshotLimit = 524_288
    static let defaultTotalSnapshotLimit = 16_777_216

    private let repo: Workspace
    private let config: Configuration
    private let store: StateStore
    private let proposal: URL
    private let workspace: URL
    private let perFileSnapshotLimit: Int
    private let totalSnapshotLimit: Int
    private var before: [String: Int] = [:]
    private var after: [String: Int] = [:]
    private var inventoryCache: WorkspaceFiles.InventoryCache? = WorkspaceFiles.InventoryCache()
    private var beforeText: [String: String] = [:]
    private var beforeFileSizes: [String: Int] = [:]
    private var beforeLargeVerificationCounts: [String: PatchGuard.VerificationMarkerCounts] = [:]
    private var beforeSymlinks: Set<String> = []
    private var candidateDiff: String = ""
    let recent: [Record]
    var record: Record

    var harnessWorkspace: URL { workspace }
    var harnessSourceRoot: URL? { nil }
    var checkSourceRoot: URL { workspace }
    var ioRejectionOnError: Bool { config.workspace.mode == .io }
    var skipsEmptyCheckPhases: Bool { false }
    var hasReviewCollectionPhase: Bool { false }
    var hasCleanupPhase: Bool { false }

    init(
        repo: Workspace, config: Configuration, harnessName: String, store: StateStore, sessionID: String, taskPath: String?,
        perFileSnapshotLimit: Int = defaultPerFileSnapshotLimit, totalSnapshotLimit: Int = defaultTotalSnapshotLimit
    ) throws {
        self.repo = repo
        self.config = config
        self.store = store
        self.perFileSnapshotLimit = perFileSnapshotLimit
        self.totalSnapshotLimit = totalSnapshotLimit
        recent = try store.recent(branch: "workspace")
        var initialRecord = Record(
            id: UUID().uuidString.lowercased(), sessionID: sessionID, harness: harnessName, repository: repo.root.path,
            branch: "workspace", started: Date(), outcome: .running)
        initialRecord.taskPath = taskPath
        initialRecord.delivery = .local
        initialRecord.mode = config.workspace.mode
        initialRecord.checkout = repo.root.path
        record = initialRecord
        proposal = store.directory.resolvingSymlinksInPath().appendingPathComponent("proposal-" + initialRecord.id)
        workspace = config.workspace.mode == .io ? proposal : repo.root
    }

    private func inventory() throws -> [String: Int] {
        try WorkspaceFiles.inventory(
            workspace, excludingMetadata: config.workspace.mode != .io, extraExclusions: config.workspace.inventorySkips ?? [],
            cache: &inventoryCache)
    }

    func setup() throws {
        let fm = FileManager.default
        if config.workspace.mode == .io {
            try fm.createDirectory(at: proposal, withIntermediateDirectories: true)
            for path in [config.io.inputDir, config.io.outputDir] {
                let destination = proposal.appendingPathComponent(path)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try WorkspaceFiles.validatePath(repo.root.appendingPathComponent(path), within: repo.root)
                try WorkspaceFiles.copy(repo.root.appendingPathComponent(path), to: destination)
            }
        }
        before = try inventory()
        if config.workspace.mode != .io { capturePreRunSnapshots(for: Array(before.keys)) }
    }

    private func capturePreRunSnapshots(for paths: [String]) {
        let fm = FileManager.default
        var total = 0
        beforeText = [:]
        beforeFileSizes = [:]
        beforeLargeVerificationCounts = [:]
        beforeSymlinks = []
        let trackVerification = config.limits.strictVerificationGuard
        for path in paths.sorted() where !path.hasSuffix("/") {
            let url = workspace.appendingPathComponent(path)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { continue }
            let fileType = attrs[.type] as? FileAttributeType
            if fileType == .typeSymbolicLink {
                beforeSymlinks.insert(path)
                continue
            }
            guard fileType == .typeRegular, let size = (attrs[.size] as? NSNumber)?.intValue else { continue }
            beforeFileSizes[path] = size
            if size <= perFileSnapshotLimit, total + size <= totalSnapshotLimit, let data = try? Data(contentsOf: url) {
                if data.contains(0) { continue }
                if let text = String(data: data, encoding: .utf8) {
                    beforeText[path] = text
                    total += size
                    continue
                }
            }
            if trackVerification, !PatchGuard.isDocumentationPath(path),
                let counts = try? PatchGuard.countVerificationMarkers(inFileAt: url)
            {
                beforeLargeVerificationCounts[path] = counts
            }
        }
    }

    static func unifiedDiff(path: String, oldText: String?, newText: String?, context: Int = 3) -> String {
        enum Op {
            case equal(oldIndex: Int, newIndex: Int, line: String)
            case remove(oldIndex: Int, line: String)
            case insert(newIndex: Int, line: String)

            var isEqual: Bool {
                if case .equal = self { return true }
                return false
            }
        }
        let oldLines = oldText?.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) ?? []
        let newLines = newText?.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) ?? []
        let diff = newLines.difference(from: oldLines)
        var removedIndices: Set<Int> = []
        var insertedIndices: Set<Int> = []
        for change in diff {
            switch change {
            case .remove(let offset, _, _): removedIndices.insert(offset)
            case .insert(let offset, _, _): insertedIndices.insert(offset)
            }
        }
        var ops: [Op] = []
        ops.reserveCapacity(oldLines.count + insertedIndices.count)
        var oldIdx = 0
        var newIdx = 0
        while oldIdx < oldLines.count || newIdx < newLines.count {
            if oldIdx < oldLines.count, removedIndices.contains(oldIdx) {
                ops.append(.remove(oldIndex: oldIdx, line: oldLines[oldIdx]))
                oldIdx += 1
            } else if newIdx < newLines.count, insertedIndices.contains(newIdx) {
                ops.append(.insert(newIndex: newIdx, line: newLines[newIdx]))
                newIdx += 1
            } else if oldIdx < oldLines.count && newIdx < newLines.count {
                ops.append(.equal(oldIndex: oldIdx, newIndex: newIdx, line: oldLines[oldIdx]))
                oldIdx += 1
                newIdx += 1
            } else {
                break
            }
        }
        let changeIndices = ops.indices.filter { !ops[$0].isEqual }
        guard !changeIndices.isEmpty else { return "" }

        var hunks: [ClosedRange<Int>] = []
        for idx in changeIndices {
            let low = max(0, idx - context)
            let high = min(ops.count - 1, idx + context)
            if let last = hunks.last, low <= last.upperBound + 1 {
                hunks[hunks.count - 1] = last.lowerBound...max(last.upperBound, high)
            } else {
                hunks.append(low...high)
            }
        }

        var lines = [
            "diff --git a/\(path) b/\(path)", "--- " + (oldText == nil ? "/dev/null" : "a/\(path)"),
            "+++ " + (newText == nil ? "/dev/null" : "b/\(path)"),
        ]
        for range in hunks {
            var oldCount = 0
            var newCount = 0
            var firstOld: Int?
            var firstNew: Int?
            var hunkLines: [String] = []
            for op in ops[range] {
                switch op {
                case .equal(let oi, let ni, let line):
                    if firstOld == nil { firstOld = oi + 1 }
                    if firstNew == nil { firstNew = ni + 1 }
                    oldCount += 1
                    newCount += 1
                    hunkLines.append(" " + line)
                case .remove(let oi, let line):
                    if firstOld == nil { firstOld = oi + 1 }
                    oldCount += 1
                    hunkLines.append("-" + line)
                case .insert(let ni, let line):
                    if firstNew == nil { firstNew = ni + 1 }
                    newCount += 1
                    hunkLines.append("+" + line)
                }
            }
            let oldStart = oldCount == 0 ? 0 : (firstOld ?? 1)
            let newStart = newCount == 0 ? 0 : (firstNew ?? 1)
            lines.append("@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@")
            lines.append(contentsOf: hunkLines)
        }
        return lines.joined(separator: "\n")
    }

    private struct BuiltDiff {
        var text: String
        var unscannedPaths: [String]
        var omittedDeltaBytes: Int
    }

    private func buildDiff(for paths: [String]) -> BuiltDiff {
        let fm = FileManager.default
        let inlineLimit = max(perFileSnapshotLimit, config.limits.maxPatchBytes)
        var sections: [String] = []
        var unscannedPaths: [String] = []
        var omittedDeltaBytes = 0
        for path in paths where !path.hasSuffix("/") {
            let existedBefore = before[path] != nil
            let oldText = beforeText[path]
            let url = workspace.appendingPathComponent(path)
            let existsAfter = fm.fileExists(atPath: url.path)
            let afterAttrs = existsAfter ? (try? fm.attributesOfItem(atPath: url.path)) : nil
            let isRegularAfter = afterAttrs?[.type] as? FileAttributeType == .typeRegular
            let afterSize = isRegularAfter ? (afterAttrs?[.size] as? NSNumber)?.intValue : nil
            if existedBefore && oldText == nil {
                // Pre-run file exceeded snapshot budget (or IO mode skipped pre-run text snapshots).
                if existsAfter && isRegularAfter {
                    sections.append(
                        "diff --git a/\(path) b/\(path)\n--- a/\(path)\n+++ b/\(path)\n# [pre-run snapshot omitted for large file]"
                    )
                    unscannedPaths.append(path)
                    if let afterSize, let beforeSize = beforeFileSizes[path] {
                        omittedDeltaBytes += abs(afterSize - beforeSize)
                    }
                } else if !existsAfter {
                    sections.append(
                        "diff --git a/\(path) b/\(path)\n--- a/\(path)\n+++ /dev/null\n# [pre-run snapshot omitted for large file]"
                    )
                    unscannedPaths.append(path)
                    if let beforeSize = beforeFileSizes[path] { omittedDeltaBytes += beforeSize }
                }
                continue
            }
            if existsAfter, isRegularAfter, let afterSize, afterSize > inlineLimit {
                let oldHeader = existedBefore ? "a/\(path)" : "/dev/null"
                sections.append(
                    "diff --git a/\(path) b/\(path)\n--- \(oldHeader)\n+++ b/\(path)\n# [post-run snapshot omitted for large file]"
                )
                unscannedPaths.append(path)
                omittedDeltaBytes += abs(afterSize - (beforeFileSizes[path] ?? 0))
                continue
            }
            let newText: String?
            if existsAfter, isRegularAfter, let data = try? Data(contentsOf: url) {
                if data.contains(0) {
                    newText = nil
                } else if let text = String(data: data, encoding: .utf8) {
                    newText = text
                } else {
                    let oldHeader = existedBefore ? "a/\(path)" : "/dev/null"
                    sections.append(
                        "diff --git a/\(path) b/\(path)\n--- \(oldHeader)\n+++ b/\(path)\n# [post-run snapshot omitted for non-UTF-8 file]"
                    )
                    unscannedPaths.append(path)
                    if let afterSize { omittedDeltaBytes += abs(afterSize - (beforeFileSizes[path] ?? 0)) }
                    continue
                }
            } else {
                newText = nil
            }
            if oldText == nil && newText == nil { continue }
            let rendered = Self.unifiedDiff(path: path, oldText: oldText, newText: newText)
            if !rendered.isEmpty { sections.append(rendered) }
        }
        return BuiltDiff(
            text: sections.joined(separator: "\n"), unscannedPaths: unscannedPaths, omittedDeltaBytes: omittedDeltaBytes)
    }

    func assertBaselineUnchanged() throws {
        guard try inventory() == before else { throw AgentError.message("Baseline checks modified workspace files") }
    }

    func collectAndValidateCandidate(
        claimingCompletion: Bool,
        validateGitCandidate: (_ paths: [String], _ worktree: URL, _ baseline: String) async throws -> Void
    ) async throws -> (paths: [String], hasCandidate: Bool) {
        after = try inventory()
        let paths = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
        guard paths.filter({ !$0.hasSuffix("/") }).count <= config.limits.maxChangedFiles else {
            throw AgentError.message("Change exceeds maxChangedFiles")
        }
        for path in paths { try WorkspaceFiles.validateChange(path: path, protectedPaths: config.workspace.protectedPaths) }
        if !paths.isEmpty {
            let isIO = config.workspace.mode == .io
            let fm = FileManager.default
            if !isIO {
                for path in paths where !path.hasSuffix("/") {
                    let url = workspace.appendingPathComponent(path)
                    // Use lstat-backed attributesOfItem without fileExists so dangling symlinks are still detected.
                    let attrs = try? fm.attributesOfItem(atPath: url.path)
                    let fileType = attrs?[.type] as? FileAttributeType
                    if fileType == .typeSymbolicLink || beforeSymlinks.contains(path) {
                        throw AgentError.message("Symlink or submodule changes require human review")
                    }
                    if fileType == .typeRegular, let handle = try? FileHandle(forReadingFrom: url) {
                        defer { try? handle.close() }
                        if let sample = try? handle.read(upToCount: 8192), sample.contains(0) {
                            throw AgentError.message("Binary changes require human review")
                        }
                    }
                }
            }
            let built = buildDiff(for: paths)
            candidateDiff = built.text
            let strictGuard = isIO ? false : config.limits.strictVerificationGuard
            try PatchGuard.validateEnvPaths(paths, secretAllowlist: config.workspace.secretAllowlist)
            if !isIO {
                let effectiveBytes = built.text.utf8.count + built.omittedDeltaBytes
                if effectiveBytes > config.limits.maxPatchBytes {
                    throw PatchGuard.patchSizeLimitError(actual: effectiveBytes, limit: config.limits.maxPatchBytes)
                }
            }
            var verificationDelta = PatchGuard.VerificationMarkerDelta()
            for path in built.unscannedPaths {
                let url = workspace.appendingPathComponent(path)
                let checkMarkers = strictGuard && !PatchGuard.isDocumentationPath(path)
                let beforeCounts: PatchGuard.VerificationMarkerCounts?
                if checkMarkers {
                    if let oldText = beforeText[path] {
                        beforeCounts = PatchGuard.countVerificationMarkers(in: oldText)
                    } else if before[path] != nil {
                        beforeCounts = beforeLargeVerificationCounts[path]
                    } else {
                        beforeCounts = PatchGuard.VerificationMarkerCounts()
                    }
                } else {
                    beforeCounts = nil
                }
                let afterCounts: PatchGuard.VerificationMarkerCounts?
                if fm.fileExists(atPath: url.path), let attrs = try? fm.attributesOfItem(atPath: url.path),
                    attrs[.type] as? FileAttributeType == .typeRegular
                {
                    afterCounts = try PatchGuard.scanFileForSecretsAndMarkers(
                        at: url, path: path, secretAllowlist: config.workspace.secretAllowlist,
                        countVerificationMarkers: checkMarkers)
                } else {
                    afterCounts = checkMarkers ? PatchGuard.VerificationMarkerCounts() : nil
                }
                if checkMarkers, let beforeCounts, let afterCounts {
                    if beforeCounts.verification > afterCounts.verification {
                        verificationDelta.removedVerification += beforeCounts.verification - afterCounts.verification
                    } else {
                        verificationDelta.addedVerification += afterCounts.verification - beforeCounts.verification
                    }
                    if afterCounts.skips > beforeCounts.skips {
                        verificationDelta.addedSkips += afterCounts.skips - beforeCounts.skips
                    } else {
                        verificationDelta.removedSkips += beforeCounts.skips - afterCounts.skips
                    }
                }
            }
            try PatchGuard.validatePatchText(
                candidateDiff, paths: paths, maxPatchBytes: isIO ? nil : config.limits.maxPatchBytes,
                strictVerificationGuard: strictGuard, secretAllowlist: config.workspace.secretAllowlist,
                extraVerificationDelta: verificationDelta)
        } else {
            candidateDiff = ""
        }
        return (paths, !paths.isEmpty || claimingCompletion)
    }

    func prepareVerificationWorkspace() throws -> URL { workspace }

    func assertVerificationUnchanged(at directory: URL, checksPassed: Bool) throws {
        guard checksPassed else {
            record.outcome = .verificationFailed
            throw AgentError.message("Required verification failed")
        }
        guard try inventory() == after else { throw AgentError.message("Verification modified the proposed change") }
    }

    func reviewChanges(at verificationDirectory: URL) throws -> String {
        if !candidateDiff.isEmpty {
            return candidateDiff.count > 100_000
                ? String(candidateDiff.prefix(100_000)) + "\n[diff truncated to 100,000 characters]" : candidateDiff
        }
        return "Changed paths: " + record.paths.joined(separator: ", ")
    }

    func assertReviewUnchanged(verificationDirectory: URL) throws {
        guard try inventory() == after else { throw AgentError.message("Candidate changed during review") }
    }

    func publish(
        response: CommandResult, hasCandidate: Bool, deadline: TimeInterval, beginPublication: () throws -> Void
    ) async throws {
        if config.workspace.mode == .io, !record.paths.isEmpty {
            let output = repo.root.appendingPathComponent(config.io.outputDir)
            try WorkspaceFiles.validatePath(output, within: repo.root)
            try WorkspaceFiles.deliver(proposal.appendingPathComponent(config.io.outputDir), to: output)
        }
        if !record.paths.isEmpty {
            record.archivedFiles = AuditArchive.archiveDirectChanges(
                paths: record.paths, beforeSnapshots: beforeText, workspace: workspace, branch: record.branch, store: store)
        }
        record.outcome = record.paths.isEmpty ? .noCandidate : .changed
    }

    func cleanup() { if config.workspace.mode == .io { try? FileManager.default.removeItem(at: proposal) } }
}

extension WorkspaceFiles {
    static func validateRelativeDirectory(_ path: String) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
            components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" })
        else { throw AgentError.message("Path must be a relative workspace directory without empty, . or .. components") }
    }

}
