import Foundation
#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

/// Durable schedules with native scheduler installation files and a manual fallback.
public struct LocalSchedule: Codable, Sendable {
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
    public let envFile: String?

    public init(
        id: String, repository: String, executable: String, at: String, duration: String, timezone: String,
        mission: String? = nil, count: Int? = nil, mode: ExecutionMode? = nil, delivery: Delivery? = nil,
        harness: String? = nil, envFile: String? = nil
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
        self.envFile = envFile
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
        mode: ExecutionMode? = nil, delivery: Delivery? = nil, harness: String? = nil, envFile: String? = nil
    ) throws -> LocalSchedule {
        _ = try ExecutionWindow.until(at)
        _ = try ExecutionWindow.duration(duration)
        if let mission { try Missions.validateName(mission) }
        if let count, count <= 0 { throw AgentError.message("--count requires a positive integer") }
        // Reject values `run --harness` would split into an empty name, so the failure surfaces now, not at run time.
        if let harness,
            harness.components(separatedBy: ",").contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty })
        {
            throw AgentError.message("--harness requires nonempty comma-separated names")
        }
        let repo = try Workspace(at: repository)
        let resolvedEnvFile: String?
        if let envFile {
            let trimmed = envFile.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw AgentError.message("--env-file requires a nonempty path without control characters")
            }
            resolvedEnvFile = URL(fileURLWithPath: trimmed, relativeTo: repo.root).standardizedFileURL.path
        } else {
            resolvedEnvFile = nil
        }
        let schedule = LocalSchedule(
            id: UUID().uuidString.lowercased(), repository: repo.root.path, executable: executable, at: at, duration: duration,
            timezone: TimeZone.current.identifier, mission: mission, count: count, mode: mode, delivery: delivery,
            harness: harness, envFile: resolvedEnvFile)
        let stem = directory.appendingPathComponent(schedule.id)
        try JSONEncoder().encode(schedule).write(to: stem.appendingPathExtension("json"), options: .atomic)
        func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let environment = ProcessInfo.processInfo.environment
        // Never persist API keys into generated shell scripts; source runtime env files instead.
        let exportedKeys = ["PATH", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "OLLAMA_HOST"]
        let exports = exportedKeys.compactMap { key in environment[key].map { "export " + key + "=" + quote($0) + "\n" } }
            .joined()
        let defaultEnvFile = Configuration.directory(for: agent).appendingPathComponent("env").path
        let envSourcing: String
        if let resolvedEnvFile {
            envSourcing =
                "if [ ! -f " + quote(resolvedEnvFile) + " ]; then echo 'Missing env file: "
                + resolvedEnvFile.replacingOccurrences(of: "'", with: "'\\''") + "' >&2; exit 1; fi\nset -a\n. "
                + quote(resolvedEnvFile) + "\nset +a\n"
        } else {
            envSourcing =
                "if [ -f " + quote(defaultEnvFile) + " ]; then\n  set -a\n  . " + quote(defaultEnvFile) + "\n  set +a\nfi\n"
        }
        var arguments = ["run", "--duration", quote(duration)]
        if let mission { arguments += ["--mission", quote(mission)] }
        if let count { arguments += ["--count", quote(String(count))] }
        if let mode { arguments += ["--mode", quote(mode.rawValue)] }
        if let delivery { arguments += ["--delivery", quote(delivery.rawValue)] }
        if let harness { arguments += ["--harness", quote(harness)] }
        let script =
            "#!/bin/sh\n" + exports + envSourcing + "cd " + quote(repo.root.path) + " || exit 1\nexec " + quote(executable)
            + " " + arguments.joined(separator: " ") + "\n"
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

    public func install(_ id: String) throws {
        let runner = CommandRunner()
        try install(id) { executable, arguments in try runner.run(executable, arguments, cwd: directory, timeout: 30) }
    }

    public func uninstall(_ id: String) throws {
        let runner = CommandRunner()
        try uninstall(id) { executable, arguments in try runner.run(executable, arguments, cwd: directory, timeout: 30) }
    }

    func install(_ id: String, run: (String, [String]) throws -> CommandResult) throws {
        guard try list().contains(where: { $0.id == id }) else { throw AgentError.message("Unknown schedule ID") }
        #if os(macOS)
            let plist = directory.appendingPathComponent(id + ".plist")
            guard FileManager.default.fileExists(atPath: plist.path) else {
                throw AgentError.message("Missing launchd plist for schedule \(id)")
            }
            let domain = "gui/\(getuid())"
            let result = try run("/bin/launchctl", ["bootstrap", domain, plist.path])
            guard result.status == 0 else { throw AgentError.message("Failed to install launchd schedule: \(result.output)") }
        #else
            let systemdDirectory = Self.systemdUserDirectory()
            try FileManager.default.createDirectory(at: systemdDirectory, withIntermediateDirectories: true)
            for ext in ["service", "timer"] {
                let filename = "\(agent.executableName)-\(id).\(ext)"
                let source = directory.appendingPathComponent(filename)
                let destination = systemdDirectory.appendingPathComponent(filename)
                guard FileManager.default.fileExists(atPath: source.path) else {
                    throw AgentError.message("Missing systemd \(ext) unit for schedule \(id)")
                }
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.copyItem(at: source, to: destination)
            }
            let reload = try run("/usr/bin/env", ["systemctl", "--user", "daemon-reload"])
            guard reload.status == 0 else { throw AgentError.message("Failed to reload systemd user units: \(reload.output)") }
            let enable = try run(
                "/usr/bin/env", ["systemctl", "--user", "enable", "--now", "\(agent.executableName)-\(id).timer"])
            guard enable.status == 0 else { throw AgentError.message("Failed to enable systemd timer: \(enable.output)") }
        #endif
    }

    func uninstall(_ id: String, run: (String, [String]) throws -> CommandResult) throws {
        guard try list().contains(where: { $0.id == id }) else { throw AgentError.message("Unknown schedule ID") }
        #if os(macOS)
            let target = "gui/\(getuid())/local.\(agent.executableName).\(id)"
            let result = try run("/bin/launchctl", ["bootout", target])
            guard result.status == 0 else { throw AgentError.message("Failed to uninstall launchd schedule: \(result.output)") }
        #else
            let timerName = "\(agent.executableName)-\(id).timer"
            let disable = try run("/usr/bin/env", ["systemctl", "--user", "disable", "--now", timerName])
            guard disable.status == 0 else { throw AgentError.message("Failed to disable systemd timer: \(disable.output)") }
            let systemdDirectory = Self.systemdUserDirectory()
            for ext in ["service", "timer"] {
                let url = systemdDirectory.appendingPathComponent("\(agent.executableName)-\(id).\(ext)")
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            }
            let reload = try run("/usr/bin/env", ["systemctl", "--user", "daemon-reload"])
            guard reload.status == 0 else { throw AgentError.message("Failed to reload systemd user units: \(reload.output)") }
        #endif
    }

    private static func systemdUserDirectory() -> URL {
        let base =
            ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].flatMap {
                $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil
            } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        return base.appendingPathComponent("systemd/user")
    }
}
