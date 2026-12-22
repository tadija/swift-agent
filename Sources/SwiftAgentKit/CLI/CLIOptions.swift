import Foundation

enum OutputFormat: String {
    case text
    case json
}

enum CLIOptions {
    /// Expand `--option=value` into `["--option", "value"]` until a bare `--` separator is reached.
    static func normalize(_ arguments: [String]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(arguments.count)
        var literalOnly = false
        for token in arguments {
            if literalOnly {
                result.append(token)
                continue
            }
            if token == "--" {
                literalOnly = true
                result.append(token)
                continue
            }
            if token.hasPrefix("--"), let eq = token.firstIndex(of: "=") {
                let name = String(token[..<eq])
                let value = String(token[token.index(after: eq)...])
                result.append(name)
                result.append(value)
            } else {
                result.append(token)
            }
        }
        return result
    }

    static let workspaceCommands: Set<String> = [
        "run", "flow", "squash", "status", "history", "logs", "stop", "config", "doctor", "mission", "task", "harness",
        "schedule", "clean", "init",
    ]

    private static func valueOptions(for command: String) -> Set<String> {
        switch command {
        case "run": return AgentCLI.runValueOptions
        case "flow", "status", "doctor", "mission", "harness", "clean": return ["--format"]
        case "squash": return ["--branch", "--into", "--base", "--message", "-m", "--harness", "--format"]
        case "history": return ["--limit", "--prune", "--format"]
        case "logs": return ["--tail"]
        case "task": return ["--body", "--format"]
        case "schedule":
            return [
                "--at", "--duration", "--days", "--mission", "--flow", "--count", "--mode", "--delivery", "--action", "--forge",
                "--branch", "--base", "--harness", "--reviewer", "--sandbox", "--instructions", "--env-file", "--tail",
                "--format",
            ]
        case "init": return ["--preset", "--name", "--directory", "--repository"]
        default: return []
        }
    }

    /// Extract global or per-command `-C DIR` / `--workspace DIR` / `--workspace=DIR` without consuming values of other options.
    static func extractWorkspace(from arguments: [String]) throws -> (workspace: String?, remaining: [String]) {
        var workspace: String?
        func setWorkspace(_ raw: String) throws {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw AgentError.message("--workspace requires a nonempty directory path")
            }
            guard workspace == nil else { throw AgentError.message("Specify only one -C / --workspace directory") }
            workspace = raw
        }

        var index = 0
        while index < arguments.count {
            let token = arguments[index]
            if token == "-C" || token == "--workspace" {
                guard index + 1 < arguments.count else { throw AgentError.message("Missing directory for \(token)") }
                try setWorkspace(arguments[index + 1])
                index += 2
            } else if token.hasPrefix("--workspace=") {
                try setWorkspace(String(token.dropFirst("--workspace=".count)))
                index += 1
            } else {
                break
            }
        }

        guard index < arguments.count else { return (workspace, []) }
        let command = arguments[index]
        var remaining: [String] = [command]
        index += 1

        guard workspaceCommands.contains(command) else {
            remaining.append(contentsOf: arguments[index...])
            return (workspace, remaining)
        }

        let valueOpts = valueOptions(for: command)
        while index < arguments.count {
            let token = arguments[index]
            if token == "--" {
                remaining.append(contentsOf: arguments[index...])
                break
            }
            if valueOpts.contains(token) {
                remaining.append(token)
                index += 1
                if index < arguments.count {
                    remaining.append(arguments[index])
                    index += 1
                }
                continue
            }
            if token.hasPrefix("--"), let eq = token.firstIndex(of: "="), valueOpts.contains(String(token[..<eq])) {
                remaining.append(token)
                index += 1
                continue
            }
            if token == "-C" || token == "--workspace" {
                guard index + 1 < arguments.count else { throw AgentError.message("Missing directory for \(token)") }
                try setWorkspace(arguments[index + 1])
                index += 2
            } else if token.hasPrefix("--workspace=") {
                try setWorkspace(String(token.dropFirst("--workspace=".count)))
                index += 1
            } else {
                remaining.append(token)
                index += 1
            }
        }
        return (workspace, remaining)
    }

    static func resolveWorkspaceDirectory(
        _ rawPath: String?, currentDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    ) throws -> URL {
        guard let rawPath else { return currentDirectory }
        let expanded: String
        if rawPath == "~" || rawPath.hasPrefix("~/") {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            expanded = rawPath == "~" ? home : home + String(rawPath.dropFirst())
        } else {
            expanded = rawPath
        }
        let baseDirectory = URL(fileURLWithPath: currentDirectory.path, isDirectory: true)
        let resolved = URL(fileURLWithPath: expanded, relativeTo: baseDirectory).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw AgentError.message("Workspace directory does not exist: \(resolved.path)")
        }
        return resolved
    }

    /// Extract `--format text|json` from an argument list, returning remaining arguments and the chosen format.
    static func extractFormat(from arguments: [String]) throws -> (format: OutputFormat, remaining: [String]) {
        let normalized = normalize(arguments)
        var format: OutputFormat = .text
        var remaining: [String] = []
        var index = 0
        while index < normalized.count {
            if normalized[index] == "--format" {
                guard index + 1 < normalized.count, let parsed = OutputFormat(rawValue: normalized[index + 1]) else {
                    throw AgentError.message("--format must be text or json")
                }
                format = parsed
                index += 2
            } else {
                remaining.append(normalized[index])
                index += 1
            }
        }
        return (format, remaining)
    }

    static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}
