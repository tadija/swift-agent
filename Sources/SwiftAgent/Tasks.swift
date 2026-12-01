import Foundation

/// Filesystem task state is managed in the invocation workspace, independently of candidate Git trees.
struct TaskQueue {
    let root: URL
    let lock: RepositoryLock

    static func validateRelativePath(_ path: String) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" }) else {
            throw AgentError.message("tasksPath must be a relative workspace directory without empty, . or .. components")
        }
    }

    init(workspace: Workspace, path: String) throws {
        try Self.validateRelativePath(path)
        root = workspace.root.appendingPathComponent(path)
        try WorkspaceFiles.validatePath(root, within: workspace.root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // One lock across product namespaces and data roots sharing this queue.
        lock = try RepositoryLock(at: root.appendingPathComponent(".swift-agent-tasks.lock"))
        do {
            for name in ["wip", "done"] {
                let directory = root.appendingPathComponent(name)
                try WorkspaceFiles.validatePath(directory, within: root)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        } catch { lock.release(); throw error }
    }

    func files(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            .filter { $0.pathExtension == "md" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { url in
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { throw AgentError.message("Tasks must be regular Markdown files: " + url.path) }
                return url
            }
    }

    func next() throws -> (url: URL, text: String, resumed: Bool)? {
        let active = try files(in: root.appendingPathComponent("wip"))
        guard active.count <= 1 else { throw AgentError.message("Multiple active tasks; leave only one Markdown file in tasks/wip") }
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
}
