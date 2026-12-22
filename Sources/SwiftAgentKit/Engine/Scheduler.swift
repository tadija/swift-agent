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
    public let days: [String]?
    public let mission: String?
    public let tasks: Bool?
    public let flow: String?
    public let count: Int?
    public let mode: ExecutionMode?
    public let delivery: Delivery?
    public let harness: String?
    public let envFile: String?
    public let reviewer: String?
    public let sandbox: SandboxMode?
    public let action: GitAction?
    public let forge: GitForge?
    public let branch: String?
    public let base: String?
    public let instructions: String?
    public let yolo: Bool?
    public let skipChecks: Bool?

    public init(
        id: String, repository: String, executable: String, at: String, duration: String, timezone: String,
        days: [String]? = nil, mission: String? = nil, tasks: Bool? = nil, flow: String? = nil, count: Int? = nil,
        mode: ExecutionMode? = nil, delivery: Delivery? = nil, harness: String? = nil, envFile: String? = nil,
        reviewer: String? = nil, sandbox: SandboxMode? = nil, action: GitAction? = nil, forge: GitForge? = nil,
        branch: String? = nil, base: String? = nil, instructions: String? = nil, yolo: Bool? = nil, skipChecks: Bool? = nil
    ) {
        self.id = id
        self.repository = repository
        self.executable = executable
        self.at = at
        self.duration = duration
        self.timezone = timezone
        self.days = days
        self.mission = mission
        self.tasks = tasks
        self.flow = flow
        self.count = count
        self.mode = mode
        self.delivery = delivery
        self.harness = harness
        self.envFile = envFile
        self.reviewer = reviewer
        self.sandbox = sandbox
        self.action = action
        self.forge = forge
        self.branch = branch
        self.base = base
        self.instructions = instructions
        self.yolo = yolo
        self.skipChecks = skipChecks
    }
}

public struct ScheduleStatus: Codable, Sendable {
    public let id: String
    public let repository: String
    public let schedule: String
    public let duration: String
    public let installed: Bool
    public let logPath: String
    public let logExists: Bool
    public let logBytes: Int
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
    private static let weekdayOrder = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
    private static let systemdDayNames: [String: String] = [
        "sun": "Sun", "mon": "Mon", "tue": "Tue", "wed": "Wed", "thu": "Thu", "fri": "Fri", "sat": "Sat",
    ]

    /// Parse `--days` specs such as `daily`, `weekdays`, `weekends`, `mon-fri`, or `mon,wed,fri`.
    static func parseDays(_ raw: String) throws -> [String]? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { throw AgentError.message("--days must not be empty") }
        if cleaned == "daily" || cleaned == "*" { return nil }
        if cleaned == "weekdays" { return ["mon", "tue", "wed", "thu", "fri"] }
        if cleaned == "weekends" { return ["sun", "sat"] }
        var selected: Set<Int> = []
        for token in cleaned.split(separator: ",", omittingEmptySubsequences: false) {
            let part = token.trimmingCharacters(in: .whitespaces)
            guard !part.isEmpty else { throw AgentError.message("Invalid --days specification: \(raw)") }
            if part.contains("-") {
                let bounds = part.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
                guard bounds.count == 2, let start = weekdayOrder.firstIndex(of: bounds[0]),
                    let end = weekdayOrder.firstIndex(of: bounds[1])
                else { throw AgentError.message("Invalid --days range: \(part)") }
                var idx = start
                while true {
                    selected.insert(idx)
                    if idx == end { break }
                    idx = (idx + 1) % 7
                }
            } else {
                guard let idx = weekdayOrder.firstIndex(of: part) else {
                    throw AgentError.message("Invalid weekday in --days: \(part). Use sun,mon,tue,wed,thu,fri,sat")
                }
                selected.insert(idx)
            }
        }
        if selected.count == 7 { return nil }
        return selected.sorted().map { weekdayOrder[$0] }
    }

    public func add(
        repository: URL, executable: String, at: String, duration: String, days: String? = nil, mission: String? = nil,
        tasks: Bool = false, flow: String? = nil, count: Int? = nil, mode: ExecutionMode? = nil, delivery: Delivery? = nil,
        harness: String? = nil, envFile: String? = nil, reviewer: String? = nil, sandbox: SandboxMode? = nil,
        action: GitAction? = nil, forge: GitForge? = nil, branch: String? = nil, base: String? = nil,
        instructions: String? = nil, yolo: Bool = false, skipChecks: Bool = false
    ) throws -> LocalSchedule {
        try add(
            workspace: try Workspace(at: repository), executable: executable, at: at, duration: duration, days: days,
            mission: mission, tasks: tasks, flow: flow, count: count, mode: mode, delivery: delivery, harness: harness,
            envFile: envFile, reviewer: reviewer, sandbox: sandbox, action: action, forge: forge, branch: branch, base: base,
            instructions: instructions, yolo: yolo, skipChecks: skipChecks)
    }

    public func addAsync(
        repository: URL, executable: String, at: String, duration: String, days: String? = nil, mission: String? = nil,
        tasks: Bool = false, flow: String? = nil, count: Int? = nil, mode: ExecutionMode? = nil, delivery: Delivery? = nil,
        harness: String? = nil, envFile: String? = nil, reviewer: String? = nil, sandbox: SandboxMode? = nil,
        action: GitAction? = nil, forge: GitForge? = nil, branch: String? = nil, base: String? = nil,
        instructions: String? = nil, yolo: Bool = false, skipChecks: Bool = false
    ) async throws -> LocalSchedule {
        try add(
            workspace: try await Workspace.open(at: repository), executable: executable, at: at, duration: duration, days: days,
            mission: mission, tasks: tasks, flow: flow, count: count, mode: mode, delivery: delivery, harness: harness,
            envFile: envFile, reviewer: reviewer, sandbox: sandbox, action: action, forge: forge, branch: branch, base: base,
            instructions: instructions, yolo: yolo, skipChecks: skipChecks)
    }

    private func add(
        workspace repo: Workspace, executable: String, at: String, duration: String, days: String?, mission: String?,
        tasks: Bool, flow: String?, count: Int?, mode: ExecutionMode?, delivery: Delivery?, harness: String?, envFile: String?,
        reviewer: String?, sandbox: SandboxMode?, action: GitAction?, forge: GitForge?, branch: String?, base: String?,
        instructions: String?, yolo: Bool, skipChecks: Bool
    ) throws -> LocalSchedule {
        _ = try ExecutionWindow.until(at)
        _ = try ExecutionWindow.duration(duration)
        let parsedDays = try days.flatMap { try Self.parseDays($0) }
        if mission != nil, flow != nil { throw AgentError.message("Choose only one of --mission or --flow") }
        if tasks, flow != nil { throw AgentError.message("Choose either --tasks or --flow, not both") }
        if let mission { try Missions.validateName(mission) }
        let resolvedFlow: String?
        if let flow {
            let trimmed = flow.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("-"),
                !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { throw AgentError.message("--flow requires a nonempty flow name or JSON path") }
            if trimmed.hasSuffix(".json") || trimmed.contains("/") {
                resolvedFlow = URL(fileURLWithPath: trimmed, relativeTo: repo.root).standardizedFileURL.path
            } else {
                try Flows.validateName(trimmed)
                resolvedFlow = trimmed
            }
        } else {
            resolvedFlow = nil
        }
        if let count, count <= 0 { throw AgentError.message("--count requires a positive integer") }
        // Reject values `run --harness` would split into an empty name, so the failure surfaces now, not at run time.
        if let harness,
            harness.components(separatedBy: ",").contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty })
        {
            throw AgentError.message("--harness requires nonempty comma-separated names")
        }
        if let reviewer, reviewer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AgentError.message("--reviewer must not be empty")
        }
        if let branch, branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || branch.hasPrefix("-") {
            throw AgentError.message("--branch must be a nonempty branch name")
        }
        if let base, base.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || base.hasPrefix("-") {
            throw AgentError.message("--base must be a nonempty revision")
        }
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
            timezone: TimeZone.current.identifier, days: parsedDays, mission: mission, tasks: tasks ? true : nil,
            flow: resolvedFlow, count: count, mode: mode, delivery: delivery, harness: harness, envFile: resolvedEnvFile,
            reviewer: reviewer, sandbox: sandbox, action: action, forge: forge, branch: branch, base: base,
            instructions: instructions, yolo: yolo ? true : nil, skipChecks: skipChecks ? true : nil)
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
        if tasks { arguments.append("--tasks") }
        if let resolvedFlow { arguments += ["--flow", quote(resolvedFlow)] }
        if let count { arguments += ["--count", quote(String(count))] }
        if let mode { arguments += ["--mode", quote(mode.rawValue)] }
        if let delivery { arguments += ["--delivery", quote(delivery.rawValue)] }
        if let action { arguments += ["--action", quote(action.rawValue)] }
        if let forge { arguments += ["--forge", quote(forge.rawValue)] }
        if let branch { arguments += ["--branch", quote(branch)] }
        if let base { arguments += ["--base", quote(base)] }
        if let harness { arguments += ["--harness", quote(harness)] }
        if let reviewer { arguments += ["--reviewer", quote(reviewer)] }
        if let sandbox { arguments += ["--sandbox", quote(sandbox.rawValue)] }
        if let instructions { arguments += ["--instructions", quote(instructions)] }
        if yolo { arguments.append("--yolo") }
        if skipChecks { arguments.append("--skip-checks") }
        let script =
            "#!/bin/sh\n" + exports + envSourcing + "cd " + quote(repo.root.path) + " || exit 1\nexec " + quote(executable)
            + " " + arguments.joined(separator: " ") + "\n"
        let scriptURL = stem.appendingPathExtension("sh")
        let logURL = stem.appendingPathExtension("log")
        try Data(script.utf8).write(to: scriptURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        let parts = at.split(separator: ":").map { Int($0)! }
        #if os(macOS)
            let calendarInterval: Any
            if let parsedDays {
                calendarInterval = parsedDays.compactMap { day -> [String: Int]? in
                    guard let weekday = Self.weekdayOrder.firstIndex(of: day) else { return nil }
                    return ["Weekday": weekday, "Hour": parts[0], "Minute": parts[1]]
                }
            } else {
                calendarInterval = ["Hour": parts[0], "Minute": parts[1]]
            }
            let plist: [String: Any] = [
                "Label": "local." + agent.executableName + "." + schedule.id, "ProgramArguments": ["/bin/sh", scriptURL.path],
                "StartCalendarInterval": calendarInterval, "StandardOutPath": logURL.path, "StandardErrorPath": logURL.path,
            ]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(
                to: stem.appendingPathExtension("plist"), options: .atomic)
        #else
            try Data(Self.systemdServiceUnit(scriptPath: scriptURL.path, logPath: logURL.path).utf8).write(
                to: directory.appendingPathComponent("\(agent.executableName)-\(schedule.id).service"), options: .atomic)
            try Data(Self.systemdTimerUnit(at: at, days: parsedDays).utf8).write(
                to: directory.appendingPathComponent("\(agent.executableName)-\(schedule.id).timer"), options: .atomic)
        #endif
        return schedule
    }

    static func systemdServiceUnit(scriptPath: String, logPath: String) -> String {
        // systemd ExecStart quoting is separate from shell quoting.
        let escapedScript = scriptPath.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "%", with: "%%")
        // StandardOutput/StandardError append: uses an unquoted absolute path and expands % specifiers.
        let escapedLog = logPath.replacingOccurrences(of: "%", with: "%%")
        return "[Service]\nType=oneshot\nExecStart=/bin/sh \"\(escapedScript)\"\n"
            + "StandardOutput=append:\(escapedLog)\nStandardError=append:\(escapedLog)\n"
    }

    static func systemdTimerUnit(at: String, days: [String]?) -> String {
        let calendarPrefix = days.map { $0.compactMap { Self.systemdDayNames[$0] }.joined(separator: ",") + " " } ?? ""
        return "[Timer]\nOnCalendar=\(calendarPrefix)*-*-* \(at):00\nPersistent=false\n[Install]\nWantedBy=timers.target\n"
    }

    public func status(id: String? = nil) throws -> [ScheduleStatus] {
        let runner = CommandRunner()
        return try status(id: id) { executable, arguments in try runner.run(executable, arguments, cwd: directory, timeout: 10)
        }
    }

    public func statusAsync(id: String? = nil) async throws -> [ScheduleStatus] {
        let runner = CommandRunner()
        return try await statusAsync(id: id) { executable, arguments in
            try await runner.runAsync(executable, arguments, cwd: directory, timeout: 10)
        }
    }

    func status(id: String? = nil, run: (String, [String]) throws -> CommandResult) throws -> [ScheduleStatus] {
        try selectSchedules(id: id).map { item in makeScheduleStatus(item, installed: isInstalled(item.id, run: run)) }
    }

    func statusAsync(id: String? = nil, run: (String, [String]) async throws -> CommandResult) async throws -> [ScheduleStatus]
    {
        var results: [ScheduleStatus] = []
        for item in try selectSchedules(id: id) {
            results.append(makeScheduleStatus(item, installed: await isInstalledAsync(item.id, run: run)))
        }
        return results
    }

    private func selectSchedules(id: String?) throws -> [LocalSchedule] {
        let all = try list()
        guard let id else { return all }
        guard let match = all.first(where: { $0.id == id }) else { throw AgentError.message("Unknown schedule ID") }
        return [match]
    }

    private func makeScheduleStatus(_ item: LocalSchedule, installed: Bool) -> ScheduleStatus {
        let logURL = directory.appendingPathComponent(item.id + ".log")
        let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path)
        let bytes = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        let dayLabel = item.days.map { $0.joined(separator: ",") } ?? "daily"
        return ScheduleStatus(
            id: item.id, repository: item.repository, schedule: "\(dayLabel) \(item.at)", duration: item.duration,
            installed: installed, logPath: logURL.path, logExists: attrs != nil, logBytes: bytes)
    }

    private func requireSchedule(_ id: String) throws {
        guard try list().contains(where: { $0.id == id }) else { throw AgentError.message("Unknown schedule ID") }
    }

    public func logs(_ id: String, tail: Int? = nil) throws -> String {
        try requireSchedule(id)
        let logURL = directory.appendingPathComponent(id + ".log")
        guard FileManager.default.fileExists(atPath: logURL.path) else { return "" }
        let text = String(decoding: try Data(contentsOf: logURL), as: UTF8.self)
        guard let tail else { return text }
        guard tail > 0 else { throw AgentError.message("--tail requires a positive integer") }
        let body = text.hasSuffix("\n") ? String(text.dropLast()) : text
        return body.split(separator: "\n", omittingEmptySubsequences: false).suffix(tail).joined(separator: "\n")
    }
    public func remove(_ id: String) throws {
        let runner = CommandRunner()
        try remove(id) { executable, arguments in try runner.run(executable, arguments, cwd: directory, timeout: 30) }
    }

    public func removeAsync(_ id: String) async throws {
        let runner = CommandRunner()
        try await removeAsync(id) { executable, arguments in
            try await runner.runAsync(executable, arguments, cwd: directory, timeout: 30)
        }
    }

    private func installedProbeCommand(for id: String) -> (executable: String, arguments: [String])? {
        #if os(macOS)
            return ("/bin/launchctl", ["print", "gui/\(getuid())/local.\(agent.executableName).\(id)"])
        #else
            return nil
        #endif
    }

    private func isInstalledWithoutProbe(_ id: String) -> Bool {
        #if os(macOS)
            return false
        #else
            return hasSystemdUnits(id)
        #endif
    }

    func isInstalled(_ id: String, run: (String, [String]) throws -> CommandResult) -> Bool {
        guard let probe = installedProbeCommand(for: id) else { return isInstalledWithoutProbe(id) }
        return (try? run(probe.executable, probe.arguments).status) == 0
    }

    func isInstalledAsync(_ id: String, run: (String, [String]) async throws -> CommandResult) async -> Bool {
        guard let probe = installedProbeCommand(for: id) else { return isInstalledWithoutProbe(id) }
        return (try? await run(probe.executable, probe.arguments).status) == 0
    }

    #if !os(macOS)
        private func hasSystemdUnits(_ id: String) -> Bool {
            let systemdDirectory = Self.systemdUserDirectory()
            return ["service", "timer"].contains { ext in
                FileManager.default.fileExists(
                    atPath: systemdDirectory.appendingPathComponent("\(agent.executableName)-\(id).\(ext)").path)
            }
        }
    #endif

    func remove(_ id: String, run: (String, [String]) throws -> CommandResult) throws {
        try requireSchedule(id)
        if isInstalled(id, run: run) { try uninstall(id, run: run) }
        try deleteScheduleFiles(id)
    }

    func removeAsync(_ id: String, run: (String, [String]) async throws -> CommandResult) async throws {
        try requireSchedule(id)
        if await isInstalledAsync(id, run: run) { try await uninstallAsync(id, run: run) }
        try deleteScheduleFiles(id)
    }

    private func deleteScheduleFiles(_ id: String) throws {
        for name in [
            id + ".json", id + ".sh", id + ".plist", id + ".log", "\(agent.executableName)-" + id + ".service",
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

    public func installAsync(_ id: String) async throws {
        let runner = CommandRunner()
        try await installAsync(id) { executable, arguments in
            try await runner.runAsync(executable, arguments, cwd: directory, timeout: 30)
        }
    }

    public func uninstall(_ id: String) throws {
        let runner = CommandRunner()
        try uninstall(id) { executable, arguments in try runner.run(executable, arguments, cwd: directory, timeout: 30) }
    }

    public func uninstallAsync(_ id: String) async throws {
        let runner = CommandRunner()
        try await uninstallAsync(id) { executable, arguments in
            try await runner.runAsync(executable, arguments, cwd: directory, timeout: 30)
        }
    }

    func install(_ id: String, run: (String, [String]) throws -> CommandResult) throws {
        try runNativeSteps(try prepareInstallSteps(id), run: run)
    }

    func installAsync(_ id: String, run: (String, [String]) async throws -> CommandResult) async throws {
        try await runNativeStepsAsync(try prepareInstallSteps(id), run: run)
    }

    func uninstall(_ id: String, run: (String, [String]) throws -> CommandResult) throws {
        try runNativeSteps(try prepareUninstallSteps(id), run: run)
    }

    func uninstallAsync(_ id: String, run: (String, [String]) async throws -> CommandResult) async throws {
        try await runNativeStepsAsync(try prepareUninstallSteps(id), run: run)
    }

    private struct NativeStep {
        let executable: String
        let arguments: [String]
        let errorPrefix: String
        var afterSuccess: (() throws -> Void)? = nil
    }

    private func runNativeSteps(_ steps: [NativeStep], run: (String, [String]) throws -> CommandResult) throws {
        for step in steps {
            let result = try run(step.executable, step.arguments)
            guard result.status == 0 else { throw AgentError.message("\(step.errorPrefix): \(result.output)") }
            try step.afterSuccess?()
        }
    }

    private func runNativeStepsAsync(_ steps: [NativeStep], run: (String, [String]) async throws -> CommandResult) async throws
    {
        for step in steps {
            let result = try await run(step.executable, step.arguments)
            guard result.status == 0 else { throw AgentError.message("\(step.errorPrefix): \(result.output)") }
            try step.afterSuccess?()
        }
    }

    private func prepareInstallSteps(_ id: String) throws -> [NativeStep] {
        try requireSchedule(id)
        #if os(macOS)
            let plist = directory.appendingPathComponent(id + ".plist")
            guard FileManager.default.fileExists(atPath: plist.path) else {
                throw AgentError.message("Missing launchd plist for schedule \(id)")
            }
            let domain = "gui/\(getuid())"
            return [
                NativeStep(
                    executable: "/bin/launchctl", arguments: ["bootstrap", domain, plist.path],
                    errorPrefix: "Failed to install launchd schedule")
            ]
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
            return [
                NativeStep(
                    executable: "/usr/bin/env", arguments: ["systemctl", "--user", "daemon-reload"],
                    errorPrefix: "Failed to reload systemd user units"),
                NativeStep(
                    executable: "/usr/bin/env",
                    arguments: ["systemctl", "--user", "enable", "--now", "\(agent.executableName)-\(id).timer"],
                    errorPrefix: "Failed to enable systemd timer"),
            ]
        #endif
    }

    private func prepareUninstallSteps(_ id: String) throws -> [NativeStep] {
        try requireSchedule(id)
        #if os(macOS)
            let target = "gui/\(getuid())/local.\(agent.executableName).\(id)"
            return [
                NativeStep(
                    executable: "/bin/launchctl", arguments: ["bootout", target],
                    errorPrefix: "Failed to uninstall launchd schedule")
            ]
        #else
            let timerName = "\(agent.executableName)-\(id).timer"
            return [
                NativeStep(
                    executable: "/usr/bin/env", arguments: ["systemctl", "--user", "disable", "--now", timerName],
                    errorPrefix: "Failed to disable systemd timer", afterSuccess: { try self.removeSystemdUnits(id) }),
                NativeStep(
                    executable: "/usr/bin/env", arguments: ["systemctl", "--user", "daemon-reload"],
                    errorPrefix: "Failed to reload systemd user units"),
            ]
        #endif
    }

    #if !os(macOS)
        private func removeSystemdUnits(_ id: String) throws {
            let systemdDirectory = Self.systemdUserDirectory()
            for ext in ["service", "timer"] {
                let url = systemdDirectory.appendingPathComponent("\(agent.executableName)-\(id).\(ext)")
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            }
        }
    #endif

    private static func systemdUserDirectory() -> URL {
        let base =
            ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].flatMap {
                $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil
            } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        return base.appendingPathComponent("systemd/user")
    }
}
