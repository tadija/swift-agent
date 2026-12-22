import Foundation

/// Compiled Markdown templates. Product overrides replace complete documents;
/// runtime mission and task-report files keep their existing precedence.
public struct TemplateCatalog: Sendable {
    struct Metadata: Decodable, Sendable {
        let placeholders: Set<String>
        let summary: String?
        let completion: String?
        let mode: String?
    }
    static let metadata = try! JSONDecoder().decode(
        [String: Metadata].self, from: Data(EmbeddedTemplateSources.metadataJSON.utf8))
    static var missionMetadata: [String: Metadata] {
        Dictionary(
            uniqueKeysWithValues: metadata.filter { $0.key.hasPrefix("missions.") }.map {
                (String($0.key.dropFirst("missions.".count)), $0.value)
            })
    }
    private let markdown: [String: String]
    private let overriddenIDs: Set<String>
    public static let bundled = TemplateCatalog(markdown: EmbeddedTemplateSources.markdown)
    public static var identifiers: [String] { metadata.keys.sorted() }

    private init(markdown: [String: String]) {
        self.markdown = markdown
        self.overriddenIDs = []
    }

    func isOverridden(_ id: String) -> Bool { overriddenIDs.contains(id) }

    /// Validates IDs and placeholder names against the bundled catalog.
    /// Mission summary and completion criteria remain structured catalog metadata.
    public init(overrides: [String: String]) throws {
        var merged = Self.bundled.markdown
        for (id, text) in overrides {
            guard let metadata = Self.metadata[id] else { throw AgentError.message("Unknown template identifier: " + id) }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentError.message("Empty template: " + id)
            }
            let unknown = Self.fields(in: text).subtracting(metadata.placeholders)
            guard unknown.isEmpty else {
                throw AgentError.message("Unknown placeholders in \(id): " + unknown.sorted().joined(separator: ", "))
            }
            merged[id] = text
        }
        self.markdown = merged
        self.overriddenIDs = Set(overrides.keys)
    }

    public func template(_ id: String) throws -> String {
        guard let text = markdown[id] else { throw AgentError.message("Unknown template identifier: " + id) }
        return text
    }

    /// One-pass substitution: supplied values are literal and never rendered again.
    public func render(_ id: String, values: [String: String] = [:]) throws -> String {
        try Self.renderText(template(id), values: values, context: id)
    }

    static func renderText(_ text: String, values: [String: String], context: String) throws -> String {
        let missing = Self.fields(in: text).subtracting(values.keys)
        guard missing.isEmpty else {
            throw AgentError.message("Missing values for \(context): " + missing.sorted().joined(separator: ", "))
        }
        let result = NSMutableString(string: text)
        for match in Self.pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            let key = (text as NSString).substring(with: match.range(at: 1))
            result.replaceCharacters(in: match.range, with: values[key]!)
        }
        return result as String
    }

    // Engine call sites use fixed IDs and supply their complete declared context.
    func text(_ id: String) -> String { try! template(id) }
    func renderKnown(_ id: String, values: [String: String] = [:]) -> String { try! render(id, values: values) }
    private static let pattern = try! NSRegularExpression(pattern: #"\{\{([^{}]+)\}\}"#)
    static func fields(in text: String) -> Set<String> {
        Set(
            pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).map {
                (text as NSString).substring(with: $0.range(at: 1))
            })
    }
}
