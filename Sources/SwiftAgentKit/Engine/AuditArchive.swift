import Foundation

/// Automatically archives root-level audit documents (`AUDIT.md`) outside Git under `<state>/archives/`
/// when they are created (initial), updated (latest), or deleted (final).
enum AuditArchive {
    static func isAuditPath(_ path: String) -> Bool {
        let normalized = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !normalized.contains("/") else { return false }
        return normalized.lowercased() == "audit.md"
    }

    static func directory(in storeDirectory: URL) -> URL {
        storeDirectory.appendingPathComponent("archives", isDirectory: true)
    }

    static func sanitizedBranch(_ branch: String) -> String {
        let mapped = branch.map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")) ? ch : "-"
        }
        let collapsed = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return collapsed.isEmpty ? "workspace" : String(collapsed.prefix(48))
    }

    private static func timestampString(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    @discardableResult static func writeSnapshot(
        filename: String, content: String, branch: String, stage: String, storeDirectory: URL, now: Date = Date()
    ) throws -> String {
        let archiveDir = directory(in: storeDirectory)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        let safeBranch = sanitizedBranch(branch)
        let safeName = URL(fileURLWithPath: filename).lastPathComponent
        let target: URL
        if stage == "latest" {
            target = archiveDir.appendingPathComponent("latest-\(safeBranch)-\(safeName)")
        } else {
            let stamp = timestampString(now)
            let base = "\(stamp)-\(safeBranch)-\(stage)"
            var candidate = archiveDir.appendingPathComponent("\(base)-\(safeName)")
            var suffix = 2
            while FileManager.default.fileExists(atPath: candidate.path) {
                candidate = archiveDir.appendingPathComponent("\(base)-\(suffix)-\(safeName)")
                suffix += 1
            }
            target = candidate
        }
        let normalized = content.hasSuffix("\n") ? content : content + "\n"
        try Data(normalized.utf8).write(to: target, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        return target.path
    }

    /// Archive created, updated, or deleted audit files from a verified Git candidate before/during publication.
    static func archiveGitChanges(
        repo: Workspace, paths: [String], initialTree: String, candidateTree: String, branch: String, store: StateStore
    ) async -> [String] {
        let auditPaths = paths.filter(isAuditPath)
        guard !auditPaths.isEmpty else { return [] }
        var archived: [String] = []
        for path in auditPaths {
            let before = try? await repo.gitAsync(["show", "\(initialTree):\(path)"])
            let after = try? await repo.gitAsync(["show", "\(candidateTree):\(path)"])
            switch (before, after) {
            case (nil, .some(let created)):
                if let saved = try? writeSnapshot(
                    filename: path, content: created, branch: branch, stage: "initial", storeDirectory: store.directory)
                {
                    archived.append(saved)
                }
                _ = try? writeSnapshot(
                    filename: path, content: created, branch: branch, stage: "latest", storeDirectory: store.directory)
            case (.some(let prior), nil):
                if let saved = try? writeSnapshot(
                    filename: path, content: prior, branch: branch, stage: "final", storeDirectory: store.directory)
                {
                    archived.append(saved)
                }
            case (.some, .some(let updated)):
                _ = try? writeSnapshot(
                    filename: path, content: updated, branch: branch, stage: "latest", storeDirectory: store.directory)
            case (nil, nil): break
            }
        }
        return archived
    }

    /// Archive created, updated, or deleted audit files from an ordinary-directory iteration.
    static func archiveDirectChanges(
        paths: [String], beforeSnapshots: [String: String], workspace: URL, branch: String, store: StateStore
    ) -> [String] {
        let auditPaths = paths.filter(isAuditPath)
        guard !auditPaths.isEmpty else { return [] }
        var archived: [String] = []
        for path in auditPaths {
            let before = beforeSnapshots[path]
            let after = try? String(contentsOf: workspace.appendingPathComponent(path), encoding: .utf8)
            switch (before, after) {
            case (nil, .some(let created)):
                if let saved = try? writeSnapshot(
                    filename: path, content: created, branch: branch, stage: "initial", storeDirectory: store.directory)
                {
                    archived.append(saved)
                }
                _ = try? writeSnapshot(
                    filename: path, content: created, branch: branch, stage: "latest", storeDirectory: store.directory)
            case (.some(let prior), nil):
                if let saved = try? writeSnapshot(
                    filename: path, content: prior, branch: branch, stage: "final", storeDirectory: store.directory)
                {
                    archived.append(saved)
                }
            case (.some, .some(let updated)):
                _ = try? writeSnapshot(
                    filename: path, content: updated, branch: branch, stage: "latest", storeDirectory: store.directory)
            case (nil, nil): break
            }
        }
        return archived
    }
}
