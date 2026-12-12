import Foundation

/// Filesystem task state is managed in the invocation workspace, independently of candidate Git trees.
struct TaskQueue {
    let root: URL
    let lock: RepositoryLock
    let reportTemplate: TaskReportTemplate?
    let templates: TemplateCatalog

    init(workspace: Workspace, path: String, reports: Bool = true, templates: TemplateCatalog = .bundled) throws {
        self.templates = templates
        try WorkspaceFiles.validateRelativeDirectory(path)
        root =
            try path == "tasks"
            ? WorkspaceFiles.conventionalDirectory("tasks", in: workspace.root) : workspace.root.appendingPathComponent(path)
        try WorkspaceFiles.validatePath(root, within: workspace.root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        reportTemplate = try reports ? TaskReportTemplate(root: root, templates: templates) : nil
        // One lock across product namespaces and data roots sharing this queue.
        lock = try RepositoryLock(at: root.appendingPathComponent(".swag-tasks.lock"))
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

    struct QueueSnapshot {
        let root: URL
        let pending: [String]
        let active: [String]
        let done: [String]
        let skipped: [String]
    }

    static func inspect(workspace: Workspace, path: String) throws -> QueueSnapshot {
        try WorkspaceFiles.validateRelativeDirectory(path)
        let root =
            try path == "tasks"
            ? WorkspaceFiles.conventionalDirectory("tasks", in: workspace.root) : workspace.root.appendingPathComponent(path)
        try WorkspaceFiles.validatePath(root, within: workspace.root)
        func list(_ directory: URL) throws -> [String] {
            guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
            return try markdownFiles(in: directory).map(\.lastPathComponent)
        }
        return QueueSnapshot(
            root: root, pending: try list(root), active: try list(root.appendingPathComponent("wip")),
            done: try list(root.appendingPathComponent("done")), skipped: try list(root.appendingPathComponent("skipped")))
    }

    private static func markdownFiles(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
        ).filter {
            $0.pathExtension == "md" && !$0.lastPathComponent.hasSuffix("-report.md")
                && $0.lastPathComponent != TaskReportTemplate.filename
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { url in
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw AgentError.message("Tasks must be regular Markdown files: " + url.path)
            }
            return url
        }
    }

    func files(in directory: URL) throws -> [URL] { try Self.markdownFiles(in: directory) }

    func add(title: String, body: String? = nil) throws -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n"), !trimmed.contains("\r") else {
            throw AgentError.message("Task title must be a nonempty single line")
        }
        let existing =
            ((try? files(in: root)) ?? []) + ((try? files(in: root.appendingPathComponent("wip"))) ?? [])
            + ((try? files(in: root.appendingPathComponent("done"))) ?? [])
            + ((try? files(in: root.appendingPathComponent("skipped"))) ?? [])
        let nextIndex =
            (existing.compactMap { url -> Int? in
                let prefix = url.deletingPathExtension().lastPathComponent.split(separator: "-").first
                return prefix.flatMap { Int($0) }
            }.max() ?? 0) + 1
        var slug = ""
        var previousHyphen = false
        for scalar in trimmed.lowercased().unicodeScalars {
            if scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar)) {
                slug.unicodeScalars.append(scalar)
                previousHyphen = false
            } else if !previousHyphen && !slug.isEmpty {
                slug.append("-")
                previousHyphen = true
            }
        }
        while slug.hasSuffix("-") { slug.removeLast() }
        if slug.count > 50 {
            slug = String(slug.prefix(50))
            while slug.hasSuffix("-") { slug.removeLast() }
        }
        if slug.isEmpty { slug = "task" }
        let filename = String(format: "%03d-%@.md", nextIndex, slug)
        let destination = root.appendingPathComponent(filename)
        try WorkspaceFiles.validatePath(destination, within: root)
        let trimmedBody = body?.trimmingCharacters(in: .whitespacesAndNewlines)
        let markdown = if let trimmedBody, !trimmedBody.isEmpty { "# \(trimmed)\n\n\(trimmedBody)\n" } else { "# \(trimmed)\n" }
        try Data(markdown.utf8).write(to: destination, options: .withoutOverwriting)
        try summary()
        return filename
    }

    func retryActive() throws -> String? {
        let active = try files(in: root.appendingPathComponent("wip"))
        guard active.count <= 1 else {
            throw AgentError.message("Multiple active tasks; leave only one Markdown file in tasks/wip")
        }
        guard let url = active.first else { return nil }
        let destination = root.appendingPathComponent(url.lastPathComponent)
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw AgentError.message("Pending task already exists: " + destination.path)
        }
        try FileManager.default.moveItem(at: url, to: destination)
        try summary()
        return url.lastPathComponent
    }

    func skipActive() throws -> String? {
        let active = try files(in: root.appendingPathComponent("wip"))
        guard active.count <= 1 else {
            throw AgentError.message("Multiple active tasks; leave only one Markdown file in tasks/wip")
        }
        guard let url = active.first else { return nil }
        let skippedDirectory = root.appendingPathComponent("skipped")
        try WorkspaceFiles.validatePath(skippedDirectory, within: root)
        try FileManager.default.createDirectory(at: skippedDirectory, withIntermediateDirectories: true)
        let destination = skippedDirectory.appendingPathComponent(url.lastPathComponent)
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw AgentError.message("Skipped task already exists: " + destination.path)
        }
        try FileManager.default.moveItem(at: url, to: destination)
        try summary()
        return url.lastPathComponent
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
        let explanation = (latest.task ?? "No executor summary.").components(separatedBy: "\n").filter {
            $0 != "SWIFT_AGENT_MISSION_COMPLETE"
        }.joined(separator: "\n")
        let checks = attempts.flatMap(\.checks).map { "- `\($0.command)`: exit \($0.status)" }.joined(separator: "\n")
        let commits = attempts.compactMap(\.commit).map { "- `\($0)`" }.joined(separator: "\n")
        let body = reportTemplate.render([
            "task_id": name, "outcome": latest.outcome.rawValue, "attempts": String(attempts.count), "summary": explanation,
            "verification": checks.isEmpty ? "No verification commands ran." : checks,
            "git_message_kind": attempts.contains(where: { $0.commit != nil }) ? "" : " proposal", "git_message": message,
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
        // skipped/ is created on first skip; list it only once it holds tasks.
        let skippedDirectory = root.appendingPathComponent("skipped")
        let skipped =
            try FileManager.default.fileExists(atPath: skippedDirectory.path)
            ? files(in: skippedDirectory).map(\.lastPathComponent) : []
        let groups =
            [("Pending", pending), ("Active", active), ("Done", done)] + (skipped.isEmpty ? [] : [("Skipped", skipped)])
        let sections = groups.map { title, names in
            "## " + title + "\n"
                + (names.isEmpty
                    ? "None."
                    : names.map { name in
                        let report = String(name.dropLast(3)) + "-report.md"
                        return "- " + name
                            + (FileManager.default.fileExists(atPath: root.appendingPathComponent(report).path)
                                ? " [report](" + report.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)! + ")"
                                : "")
                    }.joined(separator: "\n"))
        }.joined(separator: "\n\n")
        try writeReport(
            templates.renderKnown(
                "tasks.summary",
                values: [
                    "done": String(done.count), "active": String(active.count), "pending": String(pending.count),
                    "sections": sections,
                ]), named: "tasks-report.md")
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
    static var fallback: String { TemplateCatalog.bundled.text("tasks.report") }
    static var fields: Set<String> { TemplateCatalog.metadata["tasks.report"]!.placeholders }
    let markdown: String

    init(root: URL, templates: TemplateCatalog = .bundled) throws {
        let url = root.appendingPathComponent(Self.filename)
        try WorkspaceFiles.validatePath(url, within: root)
        if FileManager.default.fileExists(atPath: url.path) {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw AgentError.message("Task report template must be a regular Markdown file: " + url.path)
            }
            markdown = try Missions.read(url)
        } else {
            markdown = templates.text("tasks.report")
        }
        let unknown = TemplateCatalog.fields(in: markdown).subtracting(Self.fields)
        guard unknown.isEmpty else {
            throw AgentError.message("Unknown task report template placeholder: " + unknown.sorted().joined(separator: ", "))
        }
    }

    func render(_ values: [String: String]) -> String {
        try! TemplateCatalog.renderText(markdown, values: values, context: "tasks.report")
    }
}
