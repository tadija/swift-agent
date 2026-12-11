import Foundation

extension AgentCLI {
    struct TaskQueueReport: Codable, Sendable {
        let path: String
        let active: [String]
        let pending: [String]
        let done: [String]
        let skipped: [String]
    }

    static func updateCommand(args: [String], agent: AgentDefinition, sourceUpdate: SourceUpdateConfiguration?) throws {
        guard args.count == 1 else { throw AgentError.message("update takes no options") }
        guard let executable = Bundle.main.executableURL else { throw AgentError.message("Cannot resolve executable path") }
        if let sourceUpdate {
            try SourceUpdater(configuration: sourceUpdate, agent: agent).update(executable: executable) { print($0) }
        } else {
            throw AgentError.message("Self-update is unavailable for this agent; rebuild from its source package")
        }
    }

    static func initCommand(args rawArgs: [String], directory: URL, agent: AgentDefinition) throws {
        let args = CLIOptions.normalize(rawArgs)
        let configuration: Configuration
        if args == ["init"] {
            configuration = Configuration(agent: agent)
        } else if args.count == 3 && args[1] == "--preset" {
            configuration = try Configuration.preset(args[2], at: directory, agent: agent)
        } else {
            throw AgentError.message("Use init or init --preset NAME (auto, swift, rust, go, python, node)")
        }
        let destination = try configuration.writeNew(at: directory, agent: agent)
        print("Created \(destination.path)")
    }

    static func stopCommand(args: [String], directory: URL, runner: Runner) throws {
        guard args.count == 1 else { throw AgentError.message("stop takes no options") }
        try runner.stop(at: directory)
        print("Cancellation requested.")
    }

    static func taskCommand(args rawArgs: [String], directory: URL, agent: AgentDefinition) throws {
        let args = CLIOptions.normalize(rawArgs)
        guard args.count >= 2, ["list", "add", "retry", "skip"].contains(args[1]) else {
            throw AgentError.message("Use task list [--format json], task add TITLE [--body TEXT], task retry, or task skip")
        }
        let workspace = try Workspace(at: directory)
        let configuration = try Configuration.load(workspace: workspace, agent: agent)
        switch args[1] {
        case "list":
            let (format, remaining) = try CLIOptions.extractFormat(from: Array(args.dropFirst(2)))
            guard remaining.isEmpty else { throw AgentError.message("Use task list or task list --format json") }
            let snapshot = try TaskQueue.inspect(workspace: workspace, path: configuration.modes.tasks.tasksDir)
            let relative = String(snapshot.root.path.dropFirst(workspace.root.path.count + 1))
            if format == .json {
                let report = TaskQueueReport(
                    path: relative, active: snapshot.active, pending: snapshot.pending, done: snapshot.done,
                    skipped: snapshot.skipped)
                print(try CLIOptions.encodeJSON(report))
            } else {
                for name in snapshot.active { print("[active] \(relative)/wip/\(name)") }
                for name in snapshot.pending { print("[pending] \(relative)/\(name)") }
                for name in snapshot.done { print("[done] \(relative)/done/\(name)") }
                for name in snapshot.skipped { print("[skipped] \(relative)/skipped/\(name)") }
                if snapshot.active.isEmpty && snapshot.pending.isEmpty && snapshot.done.isEmpty && snapshot.skipped.isEmpty {
                    print("No tasks in \(relative)/.")
                }
            }
        case "add":
            let title: String
            let body: String?
            if args.count == 3 && args[2] != "--body" {
                title = args[2]
                body = nil
            } else if args.count == 5 && args[3] == "--body" {
                title = args[2]
                body = args[4]
            } else if args.count == 5 && args[2] == "--body" {
                body = args[3]
                title = args[4]
            } else {
                throw AgentError.message("Use task add TITLE [--body TEXT]")
            }
            let queue = try TaskQueue(
                workspace: workspace, path: configuration.modes.tasks.tasksDir,
                reports: configuration.modes.tasks.generateReports, templates: agent.templates)
            defer { queue.lock.release() }
            let relative = String(queue.root.path.dropFirst(workspace.root.path.count + 1))
            let filename = try queue.add(title: title, body: body)
            print("Created \(relative)/\(filename).")
        case "retry":
            guard args.count == 2 else { throw AgentError.message("task retry takes no options") }
            let queue = try TaskQueue(
                workspace: workspace, path: configuration.modes.tasks.tasksDir,
                reports: configuration.modes.tasks.generateReports, templates: agent.templates)
            defer { queue.lock.release() }
            let relative = String(queue.root.path.dropFirst(workspace.root.path.count + 1))
            if let name = try queue.retryActive() {
                print("Moved \(name) back to \(relative)/.")
            } else {
                print("No active task in \(relative)/wip/.")
            }
        case "skip":
            guard args.count == 2 else { throw AgentError.message("task skip takes no options") }
            let queue = try TaskQueue(
                workspace: workspace, path: configuration.modes.tasks.tasksDir,
                reports: configuration.modes.tasks.generateReports, templates: agent.templates)
            defer { queue.lock.release() }
            let relative = String(queue.root.path.dropFirst(workspace.root.path.count + 1))
            if let name = try queue.skipActive() {
                print("Moved \(name) to \(relative)/skipped/.")
            } else {
                print("No active task in \(relative)/wip/.")
            }
        default: break
        }
    }

    static func scheduleCommand(args rawArgs: [String], directory: URL, agent: AgentDefinition) throws {
        let args = CLIOptions.normalize(rawArgs)
        let scheduler = try Scheduler(agent: agent)
        if args.count >= 2 && args[1] == "list" {
            let (format, remaining) = try CLIOptions.extractFormat(from: Array(args.dropFirst(2)))
            guard remaining.isEmpty else { throw AgentError.message("Use schedule list or schedule list --format json") }
            let schedules = try scheduler.list()
            if format == .json {
                print(try CLIOptions.encodeJSON(schedules))
            } else {
                for schedule in schedules {
                    print(
                        "\(schedule.id) daily \(schedule.at) for \(schedule.duration) [host local time; created in \(schedule.timezone)] \(schedule.repository)"
                    )
                }
            }
        } else if args.count == 3 && args[1] == "install" {
            try scheduler.install(args[2])
            print("Installed native schedule \(args[2]).")
        } else if args.count == 3 && args[1] == "uninstall" {
            try scheduler.uninstall(args[2])
            print("Uninstalled native schedule \(args[2]).")
        } else if args.count == 3 && args[1] == "remove" {
            try scheduler.remove(args[2])
            print(
                "Removed schedule files. Run '\(agent.executableName) schedule uninstall \(args[2])' first if a native timer is installed."
            )
        } else if args.count >= 6 && args[1] == "add" {
            guard let executable = Bundle.main.executableURL?.path else {
                throw AgentError.message("Cannot resolve executable path")
            }
            var at: String?
            var duration: String?
            var mission: String?
            var count: Int?
            var mode: ExecutionMode?
            var delivery: Delivery?
            var harness: String?
            var envFile: String?
            var index = 2
            while index < args.count {
                let option = args[index]
                index += 1
                guard index < args.count else {
                    throw AgentError.message(
                        "Use schedule add --at HH:MM --duration 4h [--mission NAME] [--count N] [--mode MODE] [--delivery DELIVERY] [--harness NAME] [--env-file PATH]"
                    )
                }
                let value = args[index]
                index += 1
                switch option {
                case "--at": at = value
                case "--duration": duration = value
                case "--mission": mission = value
                case "--count":
                    guard let parsed = Int(value), parsed > 0 else {
                        throw AgentError.message("--count requires a positive integer")
                    }
                    count = parsed
                case "--mode":
                    guard let parsed = ExecutionMode(rawValue: value) else {
                        throw AgentError.message("--mode must be standard, io, or tasks")
                    }
                    mode = parsed
                case "--delivery":
                    guard let parsed = Delivery(rawValue: value) else {
                        throw AgentError.message("--delivery must be local or git")
                    }
                    delivery = parsed
                case "--harness": harness = value
                case "--env-file": envFile = value
                default: throw AgentError.message("Unknown schedule option: \(option)")
                }
            }
            guard let at, let duration else {
                throw AgentError.message(
                    "Use schedule add --at HH:MM --duration 4h, schedule list, schedule install ID, schedule uninstall ID, or schedule remove ID"
                )
            }
            let schedule = try scheduler.add(
                repository: directory, executable: executable, at: at, duration: duration, mission: mission, count: count,
                mode: mode, delivery: delivery, harness: harness, envFile: envFile)
            print(
                "Created \(schedule.id) in \(scheduler.directory.path). Run '\(agent.executableName) schedule install \(schedule.id)' to activate it, or invoke its .sh manually."
            )
        } else {
            throw AgentError.message(
                "Use schedule add --at HH:MM --duration 4h, schedule list, schedule install ID, schedule uninstall ID, or schedule remove ID"
            )
        }
    }
}
