import Foundation

/// A resolved Markdown mission and its provenance.
public struct Mission: Sendable {
    public let name: String
    public let summary: String
    public let markdown: String
    public let origin: String
    public let sourcePath: String?
    public let completionCriteria: String?

    init(
        name: String, summary: String, markdown: String, completionCriteria: String?, origin: String = "bundled",
        sourcePath: String? = nil
    ) {
        self.name = name
        self.summary = summary
        self.markdown = markdown
        self.completionCriteria = completionCriteria
        self.origin = origin
        self.sourcePath = sourcePath
    }
}

public enum Missions {
    public static let all: [Mission] = [
        Mission(
            name: "tasks", summary: "Fulfill queued Markdown assignments (tasks)",
            markdown: """
                # Tackle tasks
                Use --layout tasks to process the configured task directory. Fulfill the active assignment,
                inspect relevant workspace context, and verify its acceptance criteria. Work across attempts
                as needed. Explain changes, verification, and any blockers concisely in the final response.
                SwiftAgent owns queue transitions and task reports; do not edit them yourself.
                """, completionCriteria: nil),
        Mission(
            name: "planning", summary: "Turn an idea into actionable Markdown tasks (standard)",
            markdown: """
                # Plan tasks from an idea
                Read the idea supplied through project guidance (--instructions) and inspect relevant workspace
                context. If no idea is supplied, explain the missing input and do not claim completion.
                Reuse an existing workspace tasks directory (case-insensitive, optionally dot-prefixed, such as
                Tasks/ or .tasks/); if none exists, create tasks/. If multiple variants exist, report the
                ambiguity rather than choosing one. Write one concise Markdown assignment per task, using ordered descriptive filenames
                such as 001-add-feature.md. Each assignment must include its objective, relevant context,
                scope, dependencies by task filename, acceptance criteria, and appropriate verification.
                Order prerequisites first. Make tasks independently understandable and small enough to execute.
                Preserve existing assignments and avoid duplicates. Reserve task-report-template.md, tasks-report.md, and *-report.md for
                engine reports. Plan only; do not implement the tasks. Use standard layout for this mission;
                the resulting queue can then be executed with --mission tasks --layout tasks.
                """,
            completionCriteria: "The supplied idea is covered by actionable, ordered Markdown assignments in the workspace tasks directory, with explicit scope, dependencies, acceptance criteria, and verification."),
        Mission(
            name: "documentation", summary: "Continuously improve project documentation (standard)",
            markdown: """
                # Documentation improvement
                Inspect the project and improve one useful piece of documentation per iteration.
                Check claims against the implementation. Prefer clear examples, accurate setup instructions,
                and repairs to misleading or missing documentation. Preserve the project's style.
                """, completionCriteria: nil),
        Mission(
            name: "code-review", summary: "Continuously review and fix concrete defects (standard)",
            markdown: """
                # Code review
                Review the implementation for concrete correctness defects. Select one well-supported issue,
                fix it, and verify the behavior with an appropriate regression check. Avoid speculative rewrites.
                """, completionCriteria: nil),
        Mission(
            name: "release-notes", summary: "Produce release notes from supplied material (io)",
            markdown: """
                # Release notes
                Read all supplied input material and produce output/release-notes.md. Group user-visible
                changes, explain compatibility and migration requirements, and cite source material.
                Do not invent changes or versions. Record ambiguities explicitly.
                """,
            completionCriteria:
                "All input material is accounted for in output/release-notes.md, with user-visible changes, compatibility notes, source references, and explicit unresolved ambiguities."
        ),
        Mission(
            name: "translation", summary: "Translate supplied documents using input instructions (io)",
            markdown: """
                # Translation
                Read input instructions to determine the target language. Translate every supplied document
                into output/, preserving filenames, structure, meaning, and technical identifiers. Preserve
                existing correct translations. If the target language is unspecified, report the blocker
                and do not claim completion.
                """,
            completionCriteria:
                "Every supplied document has a complete, reviewed translation in the explicitly requested target language, preserving structure and technical identifiers."
        ),
        Mission(
            name: "data-extraction", summary: "Extract structured records from supplied material (io)",
            markdown: """
                # Structured data extraction
                Read input material and any supplied schema. Produce output/records.json and output/report.md.
                Use the supplied schema, or a simple documented array of records when none is supplied.
                Include source references, preserve missing values as null, and report ambiguous data rather
                than inventing it. Review all inputs and validate the JSON before claiming completion.
                """,
            completionCriteria:
                "All input sources have been processed, output/records.json is valid JSON conforming to the supplied or documented schema, and output/report.md documents sources, missing values, and ambiguities."
        ),
    ]

    /// Effective library, with workspace > user > bundled precedence. Only direct .md files are discovered.
    public static func discover(
        workspace: Workspace, agent: AgentDefinition = .generic, userDirectory: URL? = nil
    ) throws -> [Mission] {
        let user = userDirectory ?? Configuration.directory(for: agent).appendingPathComponent("missions")
        let local = try WorkspaceFiles.conventionalDirectory("missions", in: workspace.root)
        var library = Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) })
        for (directory, origin) in [(user, "user"), (local, "workspace")] {
            guard FileManager.default.fileExists(atPath: directory.path) else { continue }
            for url in try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
            ).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where url.pathExtension == "md" {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                let name = url.deletingPathExtension().lastPathComponent
                try validateName(name)
                let markdown = try read(url)
                let mission = Mission(
                    name: name, summary: markdown.split(separator: "\n").first.map(String.init) ?? name, markdown: markdown,
                    completionCriteria: nil, origin: origin, sourcePath: url.path)
                library[name] = mission
            }
        }
        return library.values.sorted { $0.name < $1.name }
    }

    public static func named(
        _ name: String, workspace: Workspace, agent: AgentDefinition = .generic, userDirectory: URL? = nil
    ) throws -> Mission {
        try validateName(name)
        guard
            let mission = try discover(workspace: workspace, agent: agent, userDirectory: userDirectory).first(where: {
                $0.name == name
            })
        else { throw AgentError.message("Unknown mission: \(name). Use mission list to list available missions.") }
        return mission
    }

    static func validateName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\"),
            !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw AgentError.message("Mission names must be nonempty filenames without path separators") }
    }

    static func read(_ url: URL) throws -> String {
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentError.message("Mission is empty")
            }
            return text
        } catch { throw AgentError.message("Cannot load mission at \(url.path): \(error)") }
    }

    public static func named(_ name: String) throws -> Mission {
        guard let mission = all.first(where: { $0.name == name }) else {
            throw AgentError.message("Unknown mission: \(name). Use mission list to list available missions.")
        }
        return mission
    }
}
