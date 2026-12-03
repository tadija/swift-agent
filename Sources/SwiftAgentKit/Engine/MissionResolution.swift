import Foundation

extension Configuration {
    /// Resolve text, criteria, and provenance together. Paths use the original workspace.
    public func resolvedMission(workspace: Workspace, agent: AgentDefinition = .generic) throws -> Mission {
        let selected: Mission
        if let prompt {
            guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentError.message("Prompt path must not be empty")
            }
            let url = URL(fileURLWithPath: prompt, relativeTo: workspace.root).standardizedFileURL
            selected = Mission(
                name: url.deletingPathExtension().lastPathComponent, summary: "Custom prompt", markdown: try Missions.read(url),
                completionCriteria: nil, origin: "prompt", sourcePath: url.path)
        } else if let missionName {
            selected = try Missions.named(missionName, workspace: workspace, agent: agent)
        } else if let markdown = agent.mission, !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            selected = Mission(
                name: agent.executableName, summary: agent.name, markdown: markdown, completionCriteria: nil, origin: "embedded"
            )
        } else if layout == .tasks, agent.mission == nil {
            selected = Mission(
                name: "tasks", summary: "Active task", markdown: "Fulfill the active task against this workspace.",
                completionCriteria: nil, origin: "tasks")
        } else {
            throw AgentError.message("A mission is required; use --mission NAME, --prompt PATH, or tasks layout")
        }
        return Mission(
            name: selected.name, summary: selected.summary, markdown: selected.markdown,
            completionCriteria: completionCriteria ?? selected.completionCriteria, origin: selected.origin,
            sourcePath: selected.sourcePath)
    }

    /// Mission text for consumers that do not need criteria or provenance.
    public func mission(workspace: Workspace, agent: AgentDefinition = .generic) throws -> String {
        try resolvedMission(workspace: workspace, agent: agent).markdown
    }
}
