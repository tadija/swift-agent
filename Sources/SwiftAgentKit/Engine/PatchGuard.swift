import Foundation
#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

/// Enforces patch size limits, path and binary/symlink/submodule guards, secret scanning, and verification-removal checks.
enum PatchGuard {
    struct VerificationMarkerCounts: Equatable, Sendable {
        var verification = 0
        var skips = 0
    }

    struct VerificationMarkerDelta: Equatable, Sendable {
        var removedVerification = 0
        var addedVerification = 0
        var addedSkips = 0
        var removedSkips = 0
    }

    /// Hard upper bound on streamed patch bytes in IO mode (binary diffs emit only a single header line).
    static let maxIOPatchBytes = 16_777_216
    static let defaultPatchChunkBytes = 65_536
    static let defaultPatchOverlapBytes = 512

    private static let secretPatterns: [NSRegularExpression] = [
        #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#, #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#,
        #"\b(?:ghp|gho|ghu|ghs)_[A-Za-z0-9_]{12,}\b"#, #"\bgithub_pat_[A-Za-z0-9_]{12,}\b"#, #"\bglpat-[A-Za-z0-9_-]{12,}\b"#,
        #"\bsk-(?:proj|ant|live)-[A-Za-z0-9_-]{10,}\b"#, #"\b(?:sk|rk)_live_[A-Za-z0-9]{10,}\b"#,
        #"\bxox[bpe]-[A-Za-z0-9-]{10,}\b"#, #"\bAIza[0-9A-Za-z_-]{20,}\b"#,
        #"\beyJhbGciOi[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    private static let allowedEnvTemplates: Set<String> = [".env.example", ".env.sample", ".env.template", ".env.dist"]
    private static let documentationExtensions: Set<String> = ["md", "markdown", "txt", "rst", "adoc", "org"]

    private static let verificationMarkerPattern = try! NSRegularExpression(
        pattern: #"(?i)(?:\b(?:xctassert\w*|assert\w*!?|expect)\s*\(|#expect\s*\(|@test\b|\btest\s*\(|\bswift\s+test\b)"#)
    private static let skipMarkerPattern = try! NSRegularExpression(pattern: #"(?i)(?:\.skip\s*\(|\bxctskip\s*\()"#)

    private struct CompiledAllowlistEntry {
        let pattern: String
        let regex: NSRegularExpression?
    }

    private static func isSecretEnvPath(_ path: String) -> Bool {
        let filename = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        guard filename == ".env" || filename.hasPrefix(".env.") else { return false }
        return !allowedEnvTemplates.contains(filename)
    }

    static func isDocumentationPath(_ path: String?) -> Bool {
        guard let path else { return false }
        return documentationExtensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }

    static func patchSizeLimitError(actual: Int, limit: Int) -> AgentError {
        AgentError.message("Diff exceeds maxPatchBytes limit (\(actual) > \(limit) bytes)")
    }

    static func secretDetectedError(path: String?) -> AgentError {
        if let path, !path.isEmpty { return AgentError.message("Possible secret detected in \(path); requires human review") }
        return AgentError.message("Possible secret detected in diff; requires human review")
    }

    private static func verificationRemovalError(
        removedVerification: Int, addedVerification: Int, addedSkips: Int, removedSkips: Int
    ) -> AgentError {
        var reasons: [String] = []
        if removedVerification > addedVerification {
            reasons.append("removed \(removedVerification) verification marker(s), added \(addedVerification)")
        }
        if addedSkips > removedSkips { reasons.append("added \(addedSkips) skip marker(s), removed \(removedSkips)") }
        let detail = reasons.isEmpty ? "" : " (\(reasons.joined(separator: "; ")))"
        return AgentError.message("Removal of verification requires human review" + detail)
    }

    private static func compileAllowlist(_ allowlist: [String]) -> [CompiledAllowlistEntry] {
        allowlist.map { CompiledAllowlistEntry(pattern: $0, regex: try? NSRegularExpression(pattern: $0)) }
    }

    private static func matchesAllowlist(path: String?, line: String, allowlist: [CompiledAllowlistEntry]) -> Bool {
        guard !allowlist.isEmpty else { return false }
        let range = NSRange(line.startIndex..., in: line)
        for entry in allowlist {
            if let path, fnmatch(entry.pattern, path, 0) == 0 { return true }
            if let regex = entry.regex, regex.firstMatch(in: line, range: range) != nil { return true }
        }
        return false
    }

    private static func containsSecret(_ line: String) -> Bool {
        let range = NSRange(line.startIndex..., in: line)
        return secretPatterns.contains { $0.firstMatch(in: line, range: range) != nil }
    }

    private static func matchesPattern(_ regex: NSRegularExpression, in text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func updateVerificationCounts(forLine text: String, counts: inout VerificationMarkerCounts) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.hasPrefix("//") else { return }
        if matchesPattern(verificationMarkerPattern, in: text) { counts.verification += 1 }
        if matchesPattern(skipMarkerPattern, in: text) { counts.skips += 1 }
    }

    static func countVerificationMarkers(in text: String) -> VerificationMarkerCounts {
        var counts = VerificationMarkerCounts()
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            updateVerificationCounts(forLine: String(line), counts: &counts)
        }
        return counts
    }

    static func countVerificationMarkers(
        inFileAt url: URL, chunkSize: Int = defaultPatchChunkBytes, maxLineBufferBytes: Int = defaultPatchChunkBytes
    ) throws -> VerificationMarkerCounts? {
        try scanFileForSecretsAndMarkers(
            at: url, path: url.lastPathComponent, secretAllowlist: [], scanSecrets: false, countVerificationMarkers: true,
            chunkSize: chunkSize, maxLineBufferBytes: maxLineBufferBytes)
    }

    /// Streams a regular file in bounded memory to detect secrets and/or count verification markers.
    /// Returns `nil` if the file appears binary (contains a NUL byte in the initial 8 KiB sample).
    static func scanFileForSecretsAndMarkers(
        at url: URL, path: String, secretAllowlist: [String], scanSecrets: Bool = true, countVerificationMarkers: Bool = false,
        chunkSize: Int = defaultPatchChunkBytes, maxLineBufferBytes: Int = defaultPatchChunkBytes,
        overlapBytes: Int = defaultPatchOverlapBytes
    ) throws -> VerificationMarkerCounts? {
        let compiledAllowlist = scanSecrets ? compileAllowlist(secretAllowlist) : []
        let effectiveMaxLine = max(4, maxLineBufferBytes)
        let effectiveOverlap = min(max(0, overlapBytes), effectiveMaxLine / 2)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var counts = VerificationMarkerCounts()
        var buffer = Data()
        var inOverlongLine = false
        var inspectedBinaryPrefix = 0

        func checkSecret(_ text: String) throws {
            guard scanSecrets else { return }
            if containsSecret(text), !matchesAllowlist(path: path, line: text, allowlist: compiledAllowlist) {
                throw secretDetectedError(path: path)
            }
        }

        func processCompleteLine(_ lineData: Data) throws {
            let text = String(decoding: lineData, as: UTF8.self)
            try checkSecret(text)
            if countVerificationMarkers { updateVerificationCounts(forLine: text, counts: &counts) }
        }

        func trimOverlapBuffer() {
            guard scanSecrets, effectiveOverlap > 0, buffer.count > effectiveOverlap else {
                buffer.removeAll(keepingCapacity: true)
                return
            }
            var keepStart = buffer.endIndex - effectiveOverlap
            var backoff = 0
            while backoff < 3, keepStart > buffer.startIndex, (buffer[keepStart] & 0xC0) == 0x80 {
                keepStart -= 1
                backoff += 1
            }
            buffer = Data(buffer[keepStart...])
        }

        while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
            if inspectedBinaryPrefix < 8192 {
                let sampleLength = min(chunk.count, 8192 - inspectedBinaryPrefix)
                if chunk.prefix(sampleLength).contains(0) { return nil }
                inspectedBinaryPrefix += sampleLength
            }
            buffer.append(chunk)
            while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = Data(buffer[buffer.startIndex..<newlineIndex])
                buffer.removeSubrange(buffer.startIndex...newlineIndex)
                if inOverlongLine {
                    try checkSecret(String(decoding: lineData, as: UTF8.self))
                    inOverlongLine = false
                } else {
                    try processCompleteLine(lineData)
                }
            }
            if buffer.count > effectiveMaxLine {
                inOverlongLine = true
                try checkSecret(String(decoding: buffer, as: UTF8.self))
                trimOverlapBuffer()
            }
        }

        if !buffer.isEmpty {
            if inOverlongLine {
                try checkSecret(String(decoding: buffer, as: UTF8.self))
            } else {
                try processCompleteLine(buffer)
            }
        }
        return counts
    }

    private struct PatchStreamScanner {
        enum LineKind { case unknown, added, removed, other }

        let strictVerificationGuard: Bool
        let compiledAllowlist: [CompiledAllowlistEntry]
        let maxLineBufferBytes: Int
        let overlapBytes: Int
        var currentFile: String?
        var removedVerification = 0
        var addedVerification = 0
        var addedSkips = 0
        var removedSkips = 0
        var buffer = Data()
        var inOverlongLine = false
        var activeLineKind: LineKind = .unknown

        init(
            strictVerificationGuard: Bool, secretAllowlist: [String], maxLineBufferBytes: Int = defaultPatchChunkBytes,
            overlapBytes: Int = defaultPatchOverlapBytes
        ) {
            self.strictVerificationGuard = strictVerificationGuard
            self.compiledAllowlist = PatchGuard.compileAllowlist(secretAllowlist)
            self.maxLineBufferBytes = max(4, maxLineBufferBytes)
            self.overlapBytes = min(max(0, overlapBytes), max(4, maxLineBufferBytes) / 2)
        }

        mutating func apply(_ delta: VerificationMarkerDelta) {
            removedVerification += delta.removedVerification
            addedVerification += delta.addedVerification
            addedSkips += delta.addedSkips
            removedSkips += delta.removedSkips
        }

        mutating func processCompleteLine(_ line: Substring) throws {
            if line.hasPrefix("diff --git ") {
                currentFile = nil
                return
            }
            if line.hasPrefix("--- a/") {
                currentFile = String(line.dropFirst(6))
                return
            }
            if line.hasPrefix("+++ b/") {
                currentFile = String(line.dropFirst(6))
                return
            }
            if line.hasPrefix("+") && !line.hasPrefix("+++") {
                let text = String(line.dropFirst())
                if PatchGuard.containsSecret(text),
                    !PatchGuard.matchesAllowlist(path: currentFile, line: text, allowlist: compiledAllowlist)
                {
                    throw PatchGuard.secretDetectedError(path: currentFile)
                }
                guard strictVerificationGuard, !PatchGuard.isDocumentationPath(currentFile) else { return }
                let trimmed = text.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//") else { return }
                if PatchGuard.matchesPattern(PatchGuard.verificationMarkerPattern, in: text) { addedVerification += 1 }
                if PatchGuard.matchesPattern(PatchGuard.skipMarkerPattern, in: text) { addedSkips += 1 }
            } else if line.hasPrefix("-") && !line.hasPrefix("---") {
                guard strictVerificationGuard, !PatchGuard.isDocumentationPath(currentFile) else { return }
                let text = String(line.dropFirst())
                let trimmed = text.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//") else { return }
                if PatchGuard.matchesPattern(PatchGuard.verificationMarkerPattern, in: text) { removedVerification += 1 }
                if PatchGuard.matchesPattern(PatchGuard.skipMarkerPattern, in: text) { removedSkips += 1 }
            }
        }

        private mutating func scanOverlongSegment(_ data: Data) throws {
            guard activeLineKind == .added else { return }
            let text = String(decoding: data, as: UTF8.self)
            if PatchGuard.containsSecret(text),
                !PatchGuard.matchesAllowlist(path: currentFile, line: text, allowlist: compiledAllowlist)
            {
                throw PatchGuard.secretDetectedError(path: currentFile)
            }
        }

        private mutating func flushOverlongBufferIfNeeded() throws {
            guard buffer.count > maxLineBufferBytes else { return }
            if !inOverlongLine {
                if buffer.starts(with: Data("+++".utf8)) || buffer.starts(with: Data("---".utf8)) {
                    activeLineKind = .other
                } else if buffer.first == 0x2B {
                    activeLineKind = .added
                    buffer.removeFirst()
                } else if buffer.first == 0x2D {
                    activeLineKind = .removed
                    buffer.removeFirst()
                } else {
                    activeLineKind = .other
                }
                inOverlongLine = true
            }
            try scanOverlongSegment(buffer)
            if activeLineKind == .added, overlapBytes > 0, buffer.count > overlapBytes {
                var keepStart = buffer.endIndex - overlapBytes
                var backoff = 0
                while backoff < 3, keepStart > buffer.startIndex, (buffer[keepStart] & 0xC0) == 0x80 {
                    keepStart -= 1
                    backoff += 1
                }
                buffer = Data(buffer[keepStart...])
            } else if activeLineKind != .added {
                buffer.removeAll(keepingCapacity: true)
            }
        }

        mutating func feed(_ chunk: Data) throws {
            buffer.append(chunk)
            while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = Data(buffer[buffer.startIndex..<newlineIndex])
                buffer.removeSubrange(buffer.startIndex...newlineIndex)
                if inOverlongLine {
                    try scanOverlongSegment(lineData)
                    inOverlongLine = false
                    activeLineKind = .unknown
                } else {
                    let line = String(decoding: lineData, as: UTF8.self)
                    try processCompleteLine(line[...])
                }
            }
            try flushOverlongBufferIfNeeded()
        }

        mutating func finish() throws {
            if !buffer.isEmpty {
                if inOverlongLine {
                    try scanOverlongSegment(buffer)
                } else {
                    let line = String(decoding: buffer, as: UTF8.self)
                    try processCompleteLine(line[...])
                }
                buffer.removeAll(keepingCapacity: false)
            }
            if strictVerificationGuard, removedVerification > addedVerification || addedSkips > removedSkips {
                throw PatchGuard.verificationRemovalError(
                    removedVerification: removedVerification, addedVerification: addedVerification, addedSkips: addedSkips,
                    removedSkips: removedSkips)
            }
        }
    }

    static func validateEnvPaths(_ paths: [String], secretAllowlist: [String]) throws {
        if let envFile = paths.first(where: { path in
            isSecretEnvPath(path) && !secretAllowlist.contains(where: { fnmatch($0, path, 0) == 0 })
        }) {
            throw AgentError.message("Environment secret file requires human review: \(envFile)")
        }
    }

    /// Shared patch validator used by both Git and ordinary-directory backends.
    static func validatePatchText(
        _ patch: String, paths: [String], maxPatchBytes: Int?, strictVerificationGuard: Bool, secretAllowlist: [String],
        extraVerificationDelta: VerificationMarkerDelta = VerificationMarkerDelta()
    ) throws {
        try validateEnvPaths(paths, secretAllowlist: secretAllowlist)
        if let maxPatchBytes, patch.utf8.count > maxPatchBytes {
            throw patchSizeLimitError(actual: patch.utf8.count, limit: maxPatchBytes)
        }
        var scanner = PatchStreamScanner(strictVerificationGuard: strictVerificationGuard, secretAllowlist: secretAllowlist)
        scanner.apply(extraVerificationDelta)
        for line in patch.split(separator: "\n", omittingEmptySubsequences: false) { try scanner.processCompleteLine(line) }
        try scanner.finish()
    }

    /// Streams a patch file in bounded memory, enforcing a hard byte limit even in IO mode.
    static func validatePatchFile(
        at patchFile: URL, paths: [String], maxPatchBytes: Int, strictVerificationGuard: Bool, secretAllowlist: [String],
        chunkSize: Int = defaultPatchChunkBytes, maxLineBufferBytes: Int = defaultPatchChunkBytes,
        overlapBytes: Int = defaultPatchOverlapBytes
    ) throws {
        try validateEnvPaths(paths, secretAllowlist: secretAllowlist)
        let patchByteCount =
            (try FileManager.default.attributesOfItem(atPath: patchFile.path)[.size] as? NSNumber)?.intValue ?? Int.max
        guard patchByteCount <= maxPatchBytes else { throw patchSizeLimitError(actual: patchByteCount, limit: maxPatchBytes) }
        let handle = try FileHandle(forReadingFrom: patchFile)
        defer { try? handle.close() }
        var scanner = PatchStreamScanner(
            strictVerificationGuard: strictVerificationGuard, secretAllowlist: secretAllowlist,
            maxLineBufferBytes: maxLineBufferBytes, overlapBytes: overlapBytes)
        var totalRead = 0
        while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
            totalRead += chunk.count
            guard totalRead <= maxPatchBytes else { throw patchSizeLimitError(actual: totalRead, limit: maxPatchBytes) }
            try scanner.feed(chunk)
        }
        try scanner.finish()
    }

    /// Validates staged Git candidate changes against file-count, protected-path, mode, binary, size, secret, and verification guards.
    static func validateGitCandidate(
        paths: [String], repository: Workspace, worktree: URL, baseline: String, limit: Int, protectedPaths: [String],
        maxPatchBytes: Int, allowBinary: Bool = false, strictVerificationGuard: Bool = true, secretAllowlist: [String] = []
    ) async throws {
        guard paths.count <= limit else { throw AgentError.message("Change exceeds maxChangedFiles") }
        for path in paths { try WorkspaceFiles.validateChange(path: path, protectedPaths: protectedPaths) }
        let modes = try await repository.gitAsync(["diff", "--cached", "--no-renames", "--raw", baseline, "--"], at: worktree)
        for entry in modes.split(separator: "\n") {
            let fields = entry.split(separator: " ")
            guard fields.count >= 2, ![":120000", ":160000"].contains(String(fields[0])),
                !["120000", "160000"].contains(String(fields[1]))
            else { throw AgentError.message("Symlink or submodule changes require human review") }
        }
        let diff = try await repository.gitAsync(["diff", "--cached", "--numstat", baseline, "--"], at: worktree)
        guard allowBinary || !diff.split(separator: "\n").contains(where: { $0.hasPrefix("-\t-\t") }) else {
            throw AgentError.message("Binary changes require human review")
        }
        try validateEnvPaths(paths, secretAllowlist: secretAllowlist)
        let patchDirectory = try PrivateFiles.createDirectory(prefix: "swag-diff")
        defer { try? FileManager.default.removeItem(at: patchDirectory) }
        let patchFile = patchDirectory.appendingPathComponent("patch.diff")
        try await repository.gitAsync(
            ["diff", "--cached", "--no-ext-diff", "--no-textconv", "--output=" + patchFile.path, baseline, "--"], at: worktree)
        let effectiveMaxBytes = allowBinary ? max(maxPatchBytes, maxIOPatchBytes) : maxPatchBytes
        try validatePatchFile(
            at: patchFile, paths: paths, maxPatchBytes: effectiveMaxBytes,
            strictVerificationGuard: allowBinary ? false : strictVerificationGuard, secretAllowlist: secretAllowlist)
    }
}
