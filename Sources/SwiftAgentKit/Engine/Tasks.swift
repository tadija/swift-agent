import Foundation

/// Filesystem task state is managed in the invocation workspace, independently of candidate Git trees.
struct TaskQueue {
    let root: URL
    let lock: RepositoryLock
    let reportTemplate: TaskReportTemplate?

    init(workspace: Workspace, path: String, reports: Bool = true) throws {
        try WorkspaceFiles.validateRelativeDirectory(path)
        root = try path == "tasks"
            ? WorkspaceFiles.conventionalDirectory("tasks", in: workspace.root)
            : workspace.root.appendingPathComponent(path)
        try WorkspaceFiles.validatePath(root, within: workspace.root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        reportTemplate = try reports ? TaskReportTemplate(root: root) : nil
        // One lock across product namespaces and data roots sharing this queue.
        lock = try RepositoryLock(at: root.appendingPathComponent(".swift-agent-tasks.lock"))
        do {
            for name in ["wip", "done"] {
                let directory = root.appendingPathComponent(name)
                try WorkspaceFiles.validatePath(directory, within: root)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        } catch {
            lock.release();
            throw error
        }
    }

    func files(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
        ).filter { $0.pathExtension == "md" && !$0.lastPathComponent.hasSuffix("-report.md") && $0.lastPathComponent != TaskReportTemplate.filename }.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { url in
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw AgentError.message("Tasks must be regular Markdown files: " + url.path)
            }
            return url
        }
    }

    func next() throws -> (url: URL, text: String, resumed: Bool)? {
        let active = try files(in: root.appendingPathComponent("wip"))
        guard active.count <= 1 else {
            throw AgentError.message("Multiple active tasks; leave only one Markdown file in tasks/wip")
        }
        if let url = active.first { return (url, try Missions.read(url), true) }
        guard let queued = try files(in: root).first else { return nil }
        let text = try Missions.read(queued)
        let destination = root.appendingPathComponent("wip/" + queued.lastPathComponent)
        // moveItem refuses existing destinations; the queue lock serializes cooperating processes.
        try FileManager.default.moveItem(at: queued, to: destination)
        return (destination, text, false)
    }

    func complete(_ url: URL, expected: String) throws {
        guard try Missions.read(url) == expected else { throw AgentError.message("Active task changed during execution") }
        try FileManager.default.moveItem(at: url, to: root.appendingPathComponent("done/" + url.lastPathComponent))
    }

    /// Reports are queue control state, written after delivery rather than by the harness.
    func report(task: URL, records: [Record], message: String) throws {
        guard let reportTemplate else { return }
        let name = task.deletingPathExtension().lastPathComponent
        let attempts = records.filter { $0.taskPath == records.last?.taskPath }
        guard let latest = attempts.last else { return }
        let explanation = (latest.task ?? "No executor summary.")
            .components(separatedBy: "\n").filter { $0 != "SWIFT_AGENT_MISSION_COMPLETE" }.joined(separator: "\n")
        let checks = attempts.flatMap(\.checks).map { "- `\($0.command)`: exit \($0.status)" }.joined(separator: "\n")
        let commits = attempts.compactMap(\.commit).map { "- `\($0)`" }.joined(separator: "\n")
        let body = reportTemplate.render([
            "task_id": name,
            "outcome": latest.outcome,
            "attempts": String(attempts.count),
            "summary": explanation,
            "verification": checks.isEmpty ? "No verification commands ran." : checks,
            "git_message_kind": attempts.contains(where: { $0.commit != nil }) ? "" : " proposal",
            "git_message": message,
            "commits": commits.isEmpty ? "No commit created in these attempts." : commits,
            "detail": latest.detail.map { "Detail: " + $0 } ?? "",
        ])
        try writeReport(body, named: name + "-report.md")
        try summary()
    }

    func summary() throws {
        guard reportTemplate != nil else { return }
        let pending = try files(in: root).map(\.lastPathComponent)
        let active = try files(in: root.appendingPathComponent("wip")).map(\.lastPathComponent)
        let done = try files(in: root.appendingPathComponent("done")).map(\.lastPathComponent)
        let sections = [("Pending", pending), ("Active", active), ("Done", done)].map { title, names in
            "## " + title + "\n" + (names.isEmpty ? "None." : names.map { name in
                let report = String(name.dropLast(3)) + "-report.md"
                return "- " + name + (FileManager.default.fileExists(atPath: root.appendingPathComponent(report).path)
                    ? " [report](" + report.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)! + ")" : "")
            }.joined(separator: "\n"))
        }.joined(separator: "\n\n")
        try writeReport("# Tasks report\n\nCompleted: \(done.count). Active: \(active.count). Pending: \(pending.count).\n\n" + sections,
            named: "tasks-report.md")
    }

    private func writeReport(_ text: String, named name: String) throws {
        let destination = root.appendingPathComponent(name)
        try WorkspaceFiles.validatePath(destination, within: root)
        try (text + "\n").write(to: destination, atomically: true, encoding: .utf8)
    }

}

/// Literal Markdown with one-pass substitutions; inserted values are never interpreted as templates.
struct TaskReportTemplate {
    static let filename = "task-report-template.md"
    static let fallback = """
        # {{task_id}} report

        Outcome: {{outcome}}. Attempts this session: {{attempts}}.

        {{summary}}

        ## Verification
        {{verification}}

        ## Git message{{git_message_kind}}
        {{git_message}}

        {{commits}}
        {{detail}}
        """
    static let fields: Set<String> = [
        "task_id", "outcome", "attempts", "summary", "verification", "git_message_kind", "git_message", "commits", "detail",
    ]
    let markdown: String
    private static let placeholder = try! NSRegularExpression(pattern: #"\{\{([^{}]+)\}\}"#)

    init(root: URL) throws {
        let url = root.appendingPathComponent(Self.filename)
        try WorkspaceFiles.validatePath(url, within: root)
        if FileManager.default.fileExists(atPath: url.path) {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw AgentError.message("Task report template must be a regular Markdown file: " + url.path)
            }
            markdown = try Missions.read(url)
        } else {
            markdown = Self.fallback
        }
        for match in Self.placeholder.matches(in: markdown, range: NSRange(markdown.startIndex..., in: markdown)) {
            let field = (markdown as NSString).substring(with: match.range(at: 1))
            guard Self.fields.contains(field) else {
                throw AgentError.message("Unknown task report template placeholder: " + field)
            }
        }
    }

    func render(_ values: [String: String]) -> String {
        let result = NSMutableString(string: markdown)
        for match in Self.placeholder.matches(in: markdown, range: NSRange(markdown.startIndex..., in: markdown)).reversed() {
            let field = (markdown as NSString).substring(with: match.range(at: 1))
            result.replaceCharacters(in: match.range, with: values[field] ?? "")
        }
        return result as String
    }
}
