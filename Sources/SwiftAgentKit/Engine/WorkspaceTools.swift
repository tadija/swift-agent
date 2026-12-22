import Foundation
#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

/// Typed tool schema convertible to OpenAI/Ollama function format or Anthropic `input_schema` format.
struct WorkspaceToolSchema: Sendable, Equatable {
    let name: String
    let description: String
    let parameters: JSONValue

    var openAISchema: JSONValue {
        .object([
            "type": "function",
            "function": .object(["name": .string(name), "description": .string(description), "parameters": parameters]),
        ])
    }

    var anthropicSchema: JSONValue {
        .object(["name": .string(name), "description": .string(description), "input_schema": parameters])
    }

    var geminiSchema: JSONValue {
        .object([
            "name": .string(name), "description": .string(description),
            "parameters": Self.stripAdditionalProperties(parameters),
        ])
    }

    private static func stripAdditionalProperties(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(let dict):
            var filtered: [String: JSONValue] = [:]
            for (key, entry) in dict where key != "additionalProperties" { filtered[key] = stripAdditionalProperties(entry) }
            return .object(filtered)
        case .array(let items): return .array(items.map(stripAdditionalProperties))
        default: return value
        }
    }
}

/// Workspace file and command tools exposed to native HTTP model harnesses (Ollama, OpenAI, and Anthropic).
struct WorkspaceTools: Sendable {
    let root: URL
    let protectedPaths: [String]
    let deadline: TimeInterval
    var mode: ExecutionMode = .standard
    private let commands = CommandRunner()

    var schemas: [WorkspaceToolSchema] {
        func tool(
            _ name: String, _ description: String, _ properties: [String: JSONValue], _ required: [String]
        ) -> WorkspaceToolSchema {
            WorkspaceToolSchema(
                name: name, description: description,
                parameters: .object([
                    "type": "object", "properties": .object(properties), "required": .array(required.map { .string($0) }),
                    "additionalProperties": .bool(false),
                ]))
        }
        let path: JSONValue = .object(["type": "string", "description": "Path relative to the workspace root"])
        let text: JSONValue = .object(["type": "string"])
        let boolean: JSONValue = .object(["type": "boolean"])
        let integer: JSONValue = .object(["type": "integer"])
        let runCommandDescription: String
        switch ExecutionContext.sandboxMode {
        case .off:
            runCommandDescription =
                "Execute a shell command in the worktree for Git inspection, builds, and tests. No filesystem sandbox; engine constraints still apply."
        case .workspace:
            runCommandDescription =
                "Execute a shell command in the worktree for Git inspection, builds, and tests. Writes are confined by the active OS sandbox; engine constraints still apply."
        case .strict:
            runCommandDescription =
                "Execute a shell command in the worktree for Git inspection, builds, and tests. Confined by the strict OS sandbox (workspace-only writes, credential read restrictions, and no network); engine constraints still apply."
        case .container:
            runCommandDescription =
                "Execute a shell command inside the configured container sandbox; engine constraints still apply."
        }
        return [
            tool(
                "list_files",
                "List workspace files, optionally below a directory. Respects .gitignore in Git worktrees. Output is capped; use a narrower directory when truncated.",
                ["path": path], []),
            tool(
                "read_file",
                "Read UTF-8 file lines (at most 1 MiB per file). Defaults to the first 200 lines; use start_line and line_count to page.",
                ["path": path, "start_line": integer, "line_count": integer], ["path"]),
            tool(
                "search",
                "Search files for a literal string or regular expression, optionally below a directory or matching a filename glob. Returns up to 100 matching lines.",
                [
                    "query": text, "path": path, "regex": boolean, "case_insensitive": boolean,
                    "file_pattern": .object(["type": "string", "description": "Optional glob pattern such as *.swift"]),
                ], ["query"]),
            tool(
                "write_file",
                "Create or replace a UTF-8 file. Read existing files first; preserve unrelated content. No symlinks or protected paths.",
                ["path": path, "content": text], ["path", "content"]),
            tool(
                "replace_text", "Replace exactly one occurrence of old_text in a UTF-8 file. Fails if missing or ambiguous.",
                ["path": path, "old_text": text, "new_text": text], ["path", "old_text", "new_text"]),
            tool(
                "edit_lines", "Replace an inclusive 1-based line range in a UTF-8 file with new_text. Read the file first.",
                ["path": path, "start_line": integer, "end_line": integer, "new_text": text],
                ["path", "start_line", "end_line", "new_text"]),
            tool(
                "delete_file",
                "Delete a regular file inside the workspace. Refuses directories, symlinks, and protected paths.",
                ["path": path], ["path"]),
            tool(
                "move_file",
                "Move or rename a regular file inside the workspace. Refuses overwriting existing targets, symlinks, and protected paths.",
                ["from": path, "to": path], ["from", "to"]),
            tool("run_command", runCommandDescription, ["command": text], ["command"]),
        ]
    }

    static let maxRegexPatternBytes = 1024
    static let defaultRegexSearchTimeLimit: TimeInterval = 5.0
    static let defaultRegexLineTimeLimit: TimeInterval = 0.2

    static func matchesRegex(
        _ expression: NSRegularExpression, in text: String, searchDeadline: TimeInterval,
        toolDeadline: TimeInterval = .infinity, perLineLimit: TimeInterval = defaultRegexLineTimeLimit
    ) throws -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard !ExecutionContext.isCancellationRequested else { throw AgentError.cancelled }
        if now >= toolDeadline { throw AgentError.timedOut }
        guard now < searchDeadline else {
            throw AgentError.message(
                "Search regular expression exceeded time limit; simplify the pattern or use literal search")
        }
        let lineDeadline = min(searchDeadline, now + perLineLimit)
        let range = NSRange(text.startIndex..., in: text)
        var matched = false
        var abortedByTimeout = false
        var abortedByCancellation = false
        var progressCount = 0
        expression.enumerateMatches(in: text, options: [.reportProgress], range: range) { result, flags, stop in
            if result != nil {
                matched = true
                stop.pointee = true
                return
            }
            if flags.contains(.progress) {
                progressCount += 1
                if (progressCount & 0xF) == 0 {
                    if ExecutionContext.isCancellationRequested {
                        abortedByCancellation = true
                        stop.pointee = true
                    } else if ProcessInfo.processInfo.systemUptime >= lineDeadline {
                        abortedByTimeout = true
                        stop.pointee = true
                    }
                }
            }
        }
        if abortedByCancellation { throw AgentError.cancelled }
        if abortedByTimeout {
            if ProcessInfo.processInfo.systemUptime >= toolDeadline { throw AgentError.timedOut }
            throw AgentError.message(
                "Search regular expression exceeded backtracking limit; simplify the pattern or use literal search")
        }
        return matched
    }

    func checkBudget() throws {
        guard !ExecutionContext.isCancellationRequested else { throw AgentError.cancelled }
        guard ProcessInfo.processInfo.systemUptime < deadline else { throw AgentError.timedOut }
    }

    static func bounded(_ text: String) -> String {
        let data = Data(text.utf8)
        return data.count <= 32_768 ? text : String(decoding: data.prefix(32_768), as: UTF8.self) + "\n[truncated]"
    }

    func execute(_ name: String, arguments: [String: JSONValue]) async throws -> String {
        try checkBudget()
        func string(_ key: String) throws -> String {
            guard let value = arguments[key]?.stringValue else { throw AgentError.message("Missing string argument: \(key)") }
            return value
        }
        switch name {
        case "list_files":
            return Self.bounded(try await files(below: arguments["path"]?.stringValue ?? ".").joined(separator: "\n"))
        case "read_file":
            let lines = try read(path: string("path")).components(separatedBy: "\n")
            let start = arguments["start_line"]?.intValue ?? 1
            let count = arguments["line_count"]?.intValue ?? 200
            guard start > 0, count > 0, count <= 1000 else {
                throw AgentError.message("Invalid line range (maximum 1000 lines)")
            }
            return Self.bounded(
                lines.dropFirst(start - 1).prefix(count).enumerated().map { "\(start + $0.offset): \($0.element)" }.joined(
                    separator: "\n"))
        case "search":
            let query = try string("query")
            guard !query.isEmpty else { throw AgentError.message("Search query must not be empty") }
            func bool(_ key: String) throws -> Bool {
                guard let raw = arguments[key], !raw.isNull else { return false }
                guard let value = raw.boolValue else { throw AgentError.message("Expected boolean argument: \(key)") }
                return value
            }
            let useRegex = try bool("regex")
            let caseInsensitive = try bool("case_insensitive")
            let filePattern: String?
            if let rawPattern = arguments["file_pattern"], !rawPattern.isNull {
                guard let pattern = rawPattern.stringValue, !pattern.isEmpty else {
                    throw AgentError.message("file_pattern must be a nonempty string")
                }
                filePattern = pattern
            } else {
                filePattern = nil
            }
            let expression: NSRegularExpression?
            let searchDeadline: TimeInterval
            if useRegex {
                guard query.utf8.count <= Self.maxRegexPatternBytes else {
                    throw AgentError.message(
                        "Search regular expression exceeds maximum length (\(Self.maxRegexPatternBytes) bytes)")
                }
                do {
                    expression = try NSRegularExpression(pattern: query, options: caseInsensitive ? [.caseInsensitive] : [])
                } catch { throw AgentError.message("Invalid search regular expression: \(error.localizedDescription)") }
                searchDeadline = min(deadline, ProcessInfo.processInfo.systemUptime + Self.defaultRegexSearchTimeLimit)
            } else {
                expression = nil
                searchDeadline = deadline
            }
            var matches: [String] = []
            for path in try await files(below: arguments["path"]?.stringValue ?? ".") {
                try checkBudget()
                if let filePattern {
                    let filename = URL(fileURLWithPath: path).lastPathComponent
                    guard fnmatch(filePattern, path, 0) == 0 || fnmatch(filePattern, filename, 0) == 0 else { continue }
                }
                guard let content = try? read(path: path) else { continue }
                for (line, text) in content.components(separatedBy: "\n").enumerated() {
                    let matched: Bool
                    if let expression {
                        matched = try Self.matchesRegex(
                            expression, in: text, searchDeadline: searchDeadline, toolDeadline: deadline)
                    } else if caseInsensitive {
                        matched = text.range(of: query, options: .caseInsensitive) != nil
                    } else {
                        matched = text.contains(query)
                    }
                    if matched {
                        matches.append("\(path):\(line + 1): \(text)")
                        if matches.count >= 100 { return Self.bounded(matches.joined(separator: "\n") + "\n[100 match limit]") }
                    }
                }
            }
            return Self.bounded(matches.joined(separator: "\n"))
        case "write_file":
            try write(path: string("path"), content: string("content"))
            return "File written"
        case "replace_text":
            let path = try string("path")
            let old = try string("old_text")
            let new = try string("new_text")
            let content = try read(path: path)
            guard !old.isEmpty, content.components(separatedBy: old).count == 2 else {
                throw AgentError.message("old_text must match exactly once")
            }
            try write(path: path, content: content.replacingOccurrences(of: old, with: new))
            return "Text replaced"
        case "edit_lines":
            let path = try string("path")
            let newText = try string("new_text")
            guard let start = arguments["start_line"]?.intValue, let end = arguments["end_line"]?.intValue, start > 0,
                end >= start
            else { throw AgentError.message("Invalid line range") }
            var lines = try read(path: path).components(separatedBy: "\n")
            guard end <= lines.count else {
                throw AgentError.message("Line range \(start)-\(end) exceeds file line count (\(lines.count))")
            }
            let replacement = newText.isEmpty ? [] : newText.components(separatedBy: "\n")
            lines.replaceSubrange((start - 1)...(end - 1), with: replacement)
            try write(path: path, content: lines.joined(separator: "\n"))
            return "Lines \(start)-\(end) updated"
        case "delete_file":
            let path = try string("path")
            let url = try resolve(path, writing: true)
            let fm = FileManager.default
            let attributes = try fm.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw AgentError.message("Can only delete regular files: \(path)")
            }
            try fm.removeItem(at: url)
            return "File deleted"
        case "move_file":
            let fromPath = try string("from")
            let toPath = try string("to")
            let source = try resolve(fromPath, writing: true)
            let destination = try resolve(toPath, writing: true)
            let fm = FileManager.default
            let attributes = try fm.attributesOfItem(atPath: source.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw AgentError.message("Can only move regular files: \(fromPath)")
            }
            guard !fm.fileExists(atPath: destination.path) else {
                throw AgentError.message("Destination already exists: \(toPath)")
            }
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: source, to: destination)
            return "File moved"
        case "run_command":
            let wrapped = try Sandbox.wrap(
                executable: "/bin/sh", arguments: ["-c", try string("command")], mode: ExecutionContext.sandboxMode,
                workspace: root,
                denyNetwork: ExecutionContext.sandboxMode == .strict || ExecutionContext.sandboxMode == .container)
            let scrubEnv = ExecutionContext.sandboxMode == .workspace || ExecutionContext.sandboxMode == .strict
            let result = try await commands.runAsync(
                wrapped.executable, wrapped.arguments, cwd: root,
                timeout: max(0.001, deadline - ProcessInfo.processInfo.systemUptime), scrubSensitiveEnvironment: scrubEnv)
            try checkBudget()
            return "Exit status: \(result.status)\n" + Self.bounded(result.output)
        default: throw AgentError.message("Unknown tool: \(name)")
        }
    }

    /// Refuse symlinks and traversal before touching a path, including missing files' parents.
    private func resolve(_ path: String, writing: Bool = false) throws -> URL {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !path.isEmpty, !path.hasPrefix("/"), !parts.contains(".."), !path.contains("\0") else {
            throw AgentError.message("Path must stay within the worktree")
        }
        let base = root.standardizedFileURL.resolvingSymlinksInPath()
        var url = base
        for part in parts where !part.isEmpty && part != "." {
            guard url != base || part.lowercased() != ".git" else { throw AgentError.message("Git metadata path: \(path)") }
            url.appendPathComponent(part)
            if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                attributes[.type] as? FileAttributeType == .typeSymbolicLink
            {
                throw AgentError.message("Symlinks are not supported: \(path)")
            }
        }
        guard url.path == base.path || url.path.hasPrefix(base.path + "/") else {
            throw AgentError.message("Path escapes worktree")
        }
        if writing {
            guard url != base else { throw AgentError.message("Cannot write the worktree root") }
            let relative = String(url.path.dropFirst(base.path.count + 1))
            try WorkspaceFiles.validateChange(path: relative, protectedPaths: protectedPaths)
            if mode == .io {
                guard relative.hasPrefix("output/") else { throw AgentError.message("IO edits must be inside output/") }
            }
        }
        return url
    }

    private static let skippedDirectories: Set<String> = WorkspaceFiles.defaultInventoryExclusions.union(["dist", "build"])

    private func gitListedFiles(below directory: URL, base: URL) async throws -> [String]? {
        guard mode != .io, FileManager.default.fileExists(atPath: base.appendingPathComponent(".git").path) else { return nil }
        let subpath = directory.path == base.path ? "." : String(directory.path.dropFirst(base.path.count + 1))
        let result = try await commands.runAsync(
            "/usr/bin/env",
            [
                "git", "-c", "core.hooksPath=/dev/null", "ls-files", "--cached", "--others", "--exclude-standard", "-z", "--",
                subpath,
            ], cwd: base, timeout: max(0.001, min(15, deadline - ProcessInfo.processInfo.systemUptime)),
            environment: ["GIT_TERMINAL_PROMPT": "0"])
        guard result.status == 0, !result.outputTruncated, result.outputIsUTF8 else { return nil }
        let fm = FileManager.default
        var seen: Set<String> = []
        var paths: [String] = []
        for raw in result.stdout.split(separator: "\0") {
            try checkBudget()
            let relative = String(raw)
            guard !relative.isEmpty, seen.insert(relative).inserted else { continue }
            if relative.split(separator: "/").contains(where: { Self.skippedDirectories.contains(String($0)) }) { continue }
            guard let resolved = try? resolve(relative) else { continue }
            guard (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            guard fm.fileExists(atPath: resolved.path) else { continue }
            paths.append(relative)
            guard paths.count <= 10000 else {
                throw AgentError.message("File listing exceeds 10000 entries; select a subdirectory")
            }
        }
        return paths.sorted()
    }

    private func files(below path: String) async throws -> [String] {
        let directory = try resolve(path)
        let base = root.standardizedFileURL.resolvingSymlinksInPath()
        if let listed = try await gitListedFiles(below: directory, base: base) { return listed }
        return try enumerateFiles(below: directory, base: base)
    }

    private func enumerateFiles(below directory: URL, base: URL) throws -> [String] {
        if directory.path != base.path {
            let targetRelative = String(directory.path.dropFirst(base.path.count + 1))
            if mode != .io,
                targetRelative.split(separator: "/").contains(where: { Self.skippedDirectories.contains(String($0)) })
            {
                return []
            }
            if let values = try? directory.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                values.isSymbolicLink != true, values.isRegularFile == true
            {
                return [targetRelative]
            }
        }
        let fm = FileManager.default
        guard
            let entries = fm.enumerator(
                at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
        else { return [] }
        var paths: [String] = []
        for case let url as URL in entries {
            try checkBudget()
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            let isRealDirectory = values.isDirectory == true && values.isSymbolicLink != true
            if mode != .io && Self.skippedDirectories.contains(url.lastPathComponent) {
                if isRealDirectory { entries.skipDescendants() }
                continue
            }
            guard values.isSymbolicLink != true else { continue }
            let canonical = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard canonical.hasPrefix(base.path + "/") else {
                if isRealDirectory { entries.skipDescendants() }
                continue
            }
            let relative = String(canonical.dropFirst(base.path.count + 1))
            guard (try? resolve(relative)) != nil else {
                if isRealDirectory { entries.skipDescendants() }
                continue
            }
            if values.isRegularFile == true { paths.append(relative) }
            guard paths.count <= 10000 else {
                throw AgentError.message("File listing exceeds 10000 entries; select a subdirectory")
            }
        }
        return paths.sorted()
    }

    private func read(path: String) throws -> String {
        let url = try resolve(path)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
            (attributes[.size] as? NSNumber)?.intValue ?? Int.max <= 1_048_576
        else { throw AgentError.message("Expected a regular UTF-8 file of at most 1 MiB") }
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func write(path: String, content: String) throws {
        let url = try resolve(path, writing: true)
        guard content.utf8.count <= 1_048_576 else { throw AgentError.message("File exceeds 1 MiB") }
        let files = FileManager.default
        let attributes = try? files.attributesOfItem(atPath: url.path)
        if let attributes, attributes[.type] as? FileAttributeType != .typeRegular {
            throw AgentError.message("Can only overwrite regular files")
        }
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url, options: .atomic)
        if let permissions = attributes?[.posixPermissions] {
            try files.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        }
    }
}
