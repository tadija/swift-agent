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
