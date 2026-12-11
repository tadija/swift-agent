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

extension Configuration {
    /// Resolve text, criteria, and provenance together. Paths use the original workspace.
    public func resolvedMission(workspace: Workspace, agent: AgentDefinition = .generic) throws -> Mission {
        let selected: Mission
        if let prompt = mission.prompt {
            guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentError.message("Prompt path must not be empty")
            }
            let url = URL(fileURLWithPath: prompt, relativeTo: workspace.root).standardizedFileURL
            selected = Mission(
                name: url.deletingPathExtension().lastPathComponent, summary: "Custom prompt", markdown: try Missions.read(url),
                completionCriteria: nil, origin: "prompt", sourcePath: url.path)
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
            sourcePath: selected.sourcePath)
    }

    /// Mission text for consumers that do not need criteria or provenance.
    public func mission(workspace: Workspace, agent: AgentDefinition = .generic) throws -> String {
        try resolvedMission(workspace: workspace, agent: agent).markdown
    }
}
