import Foundation

/// A resolved Markdown mission and its provenance.
public struct Mission: Sendable {
    public let name: String
    public let summary: String
    public let markdown: String
    public let origin: String
    public let sourcePath: String?
    public let completionCriteria: String?
    public let mode: ExecutionMode?

    init(
        name: String, summary: String, markdown: String, completionCriteria: String?, origin: String = "bundled",
        sourcePath: String? = nil, mode: ExecutionMode? = nil
    ) {
        self.name = name
        self.summary = summary
        self.markdown = markdown
        self.completionCriteria = completionCriteria
        self.origin = origin
        self.sourcePath = sourcePath
        self.mode = mode
    }
}

public enum Missions {
    public static var all: [Mission] { bundled(templates: .bundled) }

    static func bundled(templates: TemplateCatalog) -> [Mission] {
        TemplateCatalog.missionMetadata.keys.sorted().map { name in
            let metadata = TemplateCatalog.missionMetadata[name]!
            return Mission(
                name: name, summary: metadata.summary ?? name, markdown: templates.text("missions." + name),
                completionCriteria: metadata.completionCriteria,
                origin: templates.isOverridden("missions." + name) ? "product" : "bundled")
        }
    }

    /// Effective library, with workspace > user > bundled precedence. Only direct .md files are discovered.
    public static func discover(
        workspace: Workspace, agent: AgentDefinition = .generic, userDirectory: URL? = nil
    ) throws -> [Mission] {
        let user = userDirectory ?? Configuration.directory(for: agent).appendingPathComponent("missions")
        let local = try WorkspaceFiles.conventionalDirectory("missions", in: workspace.root)
        var library = Dictionary(uniqueKeysWithValues: bundled(templates: agent.templates).map { ($0.name, $0) })
        for (directory, origin) in [(user, "user"), (local, "workspace")] {
            guard FileManager.default.fileExists(atPath: directory.path) else { continue }
            for url in try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
            ).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where url.pathExtension == "md" {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                let name = url.deletingPathExtension().lastPathComponent
                try validateName(name)
                let raw = try read(url)
                let parsed = try parseFrontmatter(raw, path: url.path)
                let fallbackSummary = parsed.markdown.split(separator: "\n").first.map(String.init) ?? name
                let mission = Mission(
                    name: name, summary: parsed.summary ?? fallbackSummary, markdown: parsed.markdown,
                    completionCriteria: parsed.completionCriteria, origin: origin, sourcePath: url.path, mode: parsed.mode)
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

    struct ParsedMission: Sendable {
        let markdown: String
        let summary: String?
        let completionCriteria: String?
        let mode: ExecutionMode?
    }

    /// Parse optional YAML frontmatter (`summary`, `completionCriteria`, `mode`) from a Markdown mission.
    static func parseFrontmatter(_ raw: String, path: String? = nil) throws -> ParsedMission {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
            let closingIndex = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" })
        else { return ParsedMission(markdown: raw, summary: nil, completionCriteria: nil, mode: nil) }

        var summary: String?
        var completionCriteria: String?
        var mode: ExecutionMode?
        for line in lines[1..<closingIndex] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            guard let colon = trimmed.firstIndex(of: ":") else {
                throw AgentError.message("Invalid mission frontmatter line\(path.map { " in \($0)" } ?? ""): \(trimmed)")
            }
            let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
            var value = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if (value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2)
                || (value.hasPrefix("'") && value.hasSuffix("'") && value.count >= 2)
            {
                value = String(value.dropFirst().dropLast())
            }
            let normalizedValue = (value.isEmpty || value.lowercased() == "null" || value == "~") ? nil : value
            switch key {
            case "summary": summary = normalizedValue
            case "completionCriteria", "completion_criteria": completionCriteria = normalizedValue
            case "mode":
                if let normalizedValue {
                    guard let parsedMode = ExecutionMode(rawValue: normalizedValue) else {
                        throw AgentError.message("Invalid mission frontmatter mode: \(normalizedValue)")
                    }
                    mode = parsedMode
                }
            default: throw AgentError.message("Unknown mission frontmatter key\(path.map { " in \($0)" } ?? ""): \(key)")
            }
        }
        let body = lines[(closingIndex + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { throw AgentError.message("Mission body is empty\(path.map { " at \($0)" } ?? "")") }
        return ParsedMission(markdown: body, summary: summary, completionCriteria: completionCriteria, mode: mode)
    }

    public static func named(_ name: String) throws -> Mission {
        guard let mission = all.first(where: { $0.name == name }) else {
            throw AgentError.message("Unknown mission: \(name). Use mission list to list available missions.")
        }
        return mission
    }
}

extension Configuration {
    /// Resolve text, criteria, and provenance together. Paths use the original workspace.
    public func resolvedMission(workspace: Workspace, agent: AgentDefinition = .generic) throws -> Mission {
        let selected: Mission
        if let prompt = mission.prompt {
            guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentError.message("Prompt path must not be empty")
            }
            let url = URL(fileURLWithPath: prompt, relativeTo: workspace.root).standardizedFileURL
            let parsed = try Missions.parseFrontmatter(try Missions.read(url), path: url.path)
            selected = Mission(
                name: url.deletingPathExtension().lastPathComponent, summary: parsed.summary ?? "Custom prompt",
                markdown: parsed.markdown, completionCriteria: parsed.completionCriteria, origin: "prompt",
                sourcePath: url.path, mode: parsed.mode)
        } else if let missionName = mission.name {
            selected = try Missions.named(missionName, workspace: workspace, agent: agent)
        } else if let markdown = agent.mission, !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            selected = Mission(
                name: agent.executableName, summary: agent.name, markdown: markdown, completionCriteria: nil, origin: "embedded"
            )
        } else if self.workspace.mode == .tasks, agent.mission == nil {
            selected = Mission(
                name: "tasks", summary: "Active task", markdown: "Fulfill the active task against this workspace.",
                completionCriteria: nil, origin: "tasks")
        } else {
            throw AgentError.message("A mission is required; use --mission NAME, --prompt PATH, or tasks mode")
        }
        return Mission(
            name: selected.name, summary: selected.summary, markdown: selected.markdown,
            completionCriteria: mission.completionCriteria ?? selected.completionCriteria, origin: selected.origin,
            sourcePath: selected.sourcePath, mode: selected.mode)
    }

    /// Mission text for consumers that do not need criteria or provenance.
    public func mission(workspace: Workspace, agent: AgentDefinition = .generic) throws -> String {
        try resolvedMission(workspace: workspace, agent: agent).markdown
    }
}
