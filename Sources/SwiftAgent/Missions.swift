/// A small, compiled-in Markdown library. No resource bundle or network is required.
public struct Mission: Sendable {
    public let name: String
    public let summary: String
    public let markdown: String
    public let completionCriteria: String?
}

public enum Missions {
    public static let all: [Mission] = [
        Mission(name: "documentation", summary: "Continuously improve project documentation (standard)", markdown: """
        # Documentation improvement
        Inspect the project and improve one useful piece of documentation per iteration.
        Check claims against the implementation. Prefer clear examples, accurate setup instructions,
        and repairs to misleading or missing documentation. Preserve the project's style.
        """, completionCriteria: nil),
        Mission(name: "code-review", summary: "Continuously review and fix concrete defects (standard)", markdown: """
        # Code review
        Review the implementation for concrete correctness defects. Select one well-supported issue,
        fix it, and verify the behavior with an appropriate regression check. Avoid speculative rewrites.
        """, completionCriteria: nil),
        Mission(name: "release-notes", summary: "Produce release notes from supplied material (io)", markdown: """
        # Release notes
        Read all supplied input material and produce output/release-notes.md. Group user-visible
        changes, explain compatibility and migration requirements, and cite source material.
        Do not invent changes or versions. Record ambiguities explicitly.
        """, completionCriteria: "All input material is accounted for in output/release-notes.md, with user-visible changes, compatibility notes, source references, and explicit unresolved ambiguities."),
        Mission(name: "translation", summary: "Translate supplied documents using input instructions (io)", markdown: """
        # Translation
        Read input instructions to determine the target language. Translate every supplied document
        into output/, preserving filenames, structure, meaning, and technical identifiers. Preserve
        existing correct translations. If the target language is unspecified, report the blocker
        and do not claim completion.
        """, completionCriteria: "Every supplied document has a complete, reviewed translation in the explicitly requested target language, preserving structure and technical identifiers."),
        Mission(name: "data-extraction", summary: "Extract structured records from supplied material (io)", markdown: """
        # Structured data extraction
        Read input material and any supplied schema. Produce output/records.json and output/report.md.
        Use the supplied schema, or a simple documented array of records when none is supplied.
        Include source references, preserve missing values as null, and report ambiguous data rather
        than inventing it. Review all inputs and validate the JSON before claiming completion.
        """, completionCriteria: "All input sources have been processed, output/records.json is valid JSON conforming to the supplied or documented schema, and output/report.md documents sources, missing values, and ambiguities.")
    ]

    public static func named(_ name: String) throws -> Mission {
        guard let mission = all.first(where: { $0.name == name }) else {
            throw AgentError.message("Unknown mission: \(name). Use missions to list available missions.")
        }
        return mission
    }
}

extension Configuration {
    /// Custom prompts replace the entire named mission, including its completion criteria.
    /// Explicit runtime criteria apply to any mission source.
    public var resolvedCompletionCriteria: String? {
        completionCriteria ?? (prompt == nil ? missionName.flatMap { try? Missions.named($0).completionCriteria } : nil)
    }
}
