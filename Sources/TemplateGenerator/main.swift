import Foundation

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
func literal(_ value: String) -> String {
    "String(decoding: [\(value.utf8.map(String.init).joined(separator: ","))] as [UInt8], as: UTF8.self)"
}
struct Metadata: Decodable {
    let placeholders: [String]
    let summary: String?
    let completionCriteria: String?
}

func load(_ root: URL) throws -> [String: String] {
    guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey]) else {
        throw Failure("Cannot enumerate templates: " + root.path)
    }
    var result: [String: String] = [:]
    for case let url as URL in files {
        guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw Failure("Template must not be a symlink: " + url.path)
        }
        guard url.pathExtension == "md" else { continue }
        let relative = String(url.path.dropFirst(root.path.count + 1)).dropLast(3)
        let id = relative.replacingOccurrences(of: "/", with: ".").lowercased()
        let text = try String(contentsOf: url, encoding: .utf8)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, result[id] == nil else {
            throw Failure("Empty or duplicate template: " + id)
        }
        result[id] = text
    }
    return result
}
func fields(_ text: String) -> Set<String> {
    let regex = try! NSRegularExpression(pattern: #"\{\{([^{}]+)\}\}"#)
    return Set(
        regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map {
            (text as NSString).substring(with: $0.range(at: 1))
        })
}
func writeGenerated(_ source: String, to output: URL) throws {
    let data = Data(source.utf8)
    if (try? Data(contentsOf: output)) == data { return }
    try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: output, options: .atomic)
}

func missionSource(_ data: Data) throws -> String {
    guard let prompt = String(data: data, encoding: .utf8), !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { throw Failure("Mission must be nonempty UTF-8 Markdown") }
    return """
        // Generated mission. Do not edit.
        enum EmbeddedMission {
            static let prompt = \(literal(prompt))
        }

        """
}

do {
    let args = CommandLine.arguments
    if args.count == 4, args[1] == "--mission" {
        try writeGenerated(missionSource(Data(contentsOf: URL(fileURLWithPath: args[2]))), to: URL(fileURLWithPath: args[3]))
        exit(0)
    }
    guard args.count == 5 else { throw Failure("Usage: TemplateGenerator INPUT_DIR SCHEMA_DIR OUTPUT_SWIFT library|product") }
    let root = URL(fileURLWithPath: args[1])
    let schemaRoot = URL(fileURLWithPath: args[2])
    let schemaData = try Data(contentsOf: schemaRoot.appendingPathComponent("catalog.json"))
    let schema = try JSONDecoder().decode([String: Metadata].self, from: schemaData)
    let templates = FileManager.default.fileExists(atPath: root.path) ? try load(root) : [:]
    for (id, text) in templates {
        guard let metadata = schema[id] else { throw Failure("Unknown template identifier: " + id) }
        let unknown = fields(text).subtracting(metadata.placeholders)
        guard unknown.isEmpty else {
            throw Failure("Unknown placeholders in \(id): " + unknown.sorted().joined(separator: ", "))
        }
    }
    let library = args[4] == "library"
    guard library || args[4] == "product" else { throw Failure("Unknown generation mode") }
    if library {
        guard Set(templates.keys) == Set(schema.keys) else { throw Failure("Catalog and Markdown template IDs differ") }
        for (id, text) in templates {
            if id.hasPrefix("missions."), schema[id]?.summary == nil { throw Failure("Mission summary is required: " + id) }
            guard fields(text) == Set(schema[id]!.placeholders) else {
                throw Failure("Placeholder schema differs from bundled template: " + id)
            }
        }
    }
    let entries = templates.keys.sorted().map { literal($0) + ": " + literal(templates[$0]!) }.joined(separator: ",\n")
    let source: String
    if library {
        source = """
            // Generated from Templates. Do not edit.
            enum EmbeddedTemplateSources {
                static let markdown: [String: String] = [\(entries)]
                static let metadataJSON = \(literal(String(decoding: schemaData, as: UTF8.self)))
            }
            """
    } else {
        source = """
            // Generated product template overrides. Do not edit.
            enum EmbeddedTemplates {
                static let overrides: [String: String] = [\(entries.isEmpty ? ":" : entries)]
            }
            """
    }
    let output = URL(fileURLWithPath: args[3])
    let data = Data((source + "\n").utf8)
    if (try? Data(contentsOf: output)) != data {
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: output, options: .atomic)
    }
} catch {
    FileHandle.standardError.write(Data("TemplateGenerator: \(error)\n".utf8))
    exit(1)
}
