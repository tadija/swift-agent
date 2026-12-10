import Foundation

/// Durable schedules with native scheduler installation files and a manual fallback.
public struct LocalSchedule: Codable {
    public let id: String
    public let repository: String
    public let executable: String
    public let at: String
    public let duration: String
    public let timezone: String
    public let mission: String?
    public let count: Int?
    public let mode: ExecutionMode?
    public let delivery: Delivery?
    public let harness: String?

    public init(
        id: String, repository: String, executable: String, at: String, duration: String, timezone: String,
        mission: String? = nil, count: Int? = nil, mode: ExecutionMode? = nil, delivery: Delivery? = nil, harness: String? = nil
    ) {
        self.id = id
        self.repository = repository
        self.executable = executable
        self.at = at
        self.duration = duration
        self.timezone = timezone
        self.mission = mission
        self.count = count
        self.mode = mode
        self.delivery = delivery
        self.harness = harness
    }
}

public struct Scheduler {
    public let directory: URL
    private let agent: AgentDefinition
    public init(dataDirectory: URL? = nil, agent: AgentDefinition = .generic) throws {
        self.agent = agent
        directory = (dataDirectory ?? StateStore.baseDirectory(agent: agent)).appendingPathComponent("schedules")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    public func list() throws -> [LocalSchedule] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter {
            $0.pathExtension == "json"
        }.map { try JSONDecoder().decode(LocalSchedule.self, from: Data(contentsOf: $0)) }.sorted { $0.id < $1.id }
    }
    public func add(
        repository: URL, executable: String, at: String, duration: String, mission: String? = nil, count: Int? = nil,
        mode: ExecutionMode? = nil, delivery: Delivery? = nil, harness: String? = nil
    ) throws -> LocalSchedule {
        _ = try ExecutionWindow.until(at)
        _ = try ExecutionWindow.duration(duration)
        if let mission { try Missions.validateName(mission) }
        if let count, count <= 0 { throw AgentError.message("--count requires a positive integer") }
        let repo = try Workspace(at: repository)
        let schedule = LocalSchedule(
            id: UUID().uuidString.lowercased(), repository: repo.root.path, executable: executable, at: at, duration: duration,
            timezone: TimeZone.current.identifier, mission: mission, count: count, mode: mode, delivery: delivery,
            harness: harness)
        let stem = directory.appendingPathComponent(schedule.id)
        try JSONEncoder().encode(schedule).write(to: stem.appendingPathExtension("json"), options: .atomic)
        func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let environment = ProcessInfo.processInfo.environment
        let exportedKeys = [
            "PATH", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "OLLAMA_HOST", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GEMINI_API_KEY",
        ]
        let exports = exportedKeys.compactMap { key in environment[key].map { "export " + key + "=" + quote($0) + "\n" } }
            .joined()
        var arguments = ["run", "--duration", quote(duration)]
        if let mission { arguments += ["--mission", quote(mission)] }
        if let count { arguments += ["--count", quote(String(count))] }
        if let mode { arguments += ["--mode", quote(mode.rawValue)] }
        if let delivery { arguments += ["--delivery", quote(delivery.rawValue)] }
        if let harness { arguments += ["--harness", quote(harness)] }
        let script =
            "#!/bin/sh\n" + exports + "cd " + quote(repo.root.path) + " || exit 1\nexec " + quote(executable) + " "
            + arguments.joined(separator: " ") + "\n"
        let scriptURL = stem.appendingPathExtension("sh")
        try Data(script.utf8).write(to: scriptURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        let parts = at.split(separator: ":").map { Int($0)! }
        #if os(macOS)
            let plist: [String: Any] = [
                "Label": "local." + agent.executableName + "." + schedule.id, "ProgramArguments": ["/bin/sh", scriptURL.path],
                "StartCalendarInterval": ["Hour": parts[0], "Minute": parts[1]],
                "StandardOutPath": stem.appendingPathExtension("log").path,
                "StandardErrorPath": stem.appendingPathExtension("log").path,
            ]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(
                to: stem.appendingPathExtension("plist"), options: .atomic)
        #else
            // systemd quoting is separate from shell quoting.
            let escaped = scriptURL.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(
                of: "\"", with: "\\\""
            ).replacingOccurrences(of: "%", with: "%%")
            try Data("[Service]\nType=oneshot\nExecStart=/bin/sh \"\(escaped)\"\n".utf8).write(
                to: directory.appendingPathComponent("\(agent.executableName)-\(schedule.id).service"), options: .atomic)
            try Data("[Timer]\nOnCalendar=*-*-* \(at):00\nPersistent=false\n[Install]\nWantedBy=timers.target\n".utf8).write(
                to: directory.appendingPathComponent("\(agent.executableName)-\(schedule.id).timer"), options: .atomic)
        #endif
        return schedule
    }
    public func remove(_ id: String) throws {
        guard try list().contains(where: { $0.id == id }) else { throw AgentError.message("Unknown schedule ID") }
        for name in [
            id + ".json", id + ".sh", id + ".plist", "\(agent.executableName)-" + id + ".service",
            "\(agent.executableName)-" + id + ".timer",
        ] {
            let url = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }
}
