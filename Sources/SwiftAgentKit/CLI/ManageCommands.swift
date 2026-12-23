import Foundation

extension AgentCLI {
    struct TaskQueueReport: Codable, Sendable {
        let path: String
        let active: [String]
        let pending: [String]
        let done: [String]
        let skipped: [String]
    }

    static func updateCommand(args: [String], agent: AgentDefinition, sourceUpdate: SourceUpdateConfiguration?) async throws {
        guard args.count == 1 else { throw AgentError.message("update takes no options") }
        guard let executable = Bundle.main.executableURL else { throw AgentError.message("Cannot resolve executable path") }
        if let sourceUpdate {
            try await SourceUpdater(configuration: sourceUpdate, agent: agent).updateAsync(executable: executable) { print($0) }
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
        } else if args.count > 1 && args[1].hasPrefix("-") && args[1] != "--preset" {
            throw AgentError.message(
                "Unknown init option: \(args[1]). Use init or init --preset NAME (auto, swift, rust, go, python, node)")
        } else {
            throw AgentError.message("Use init or init --preset NAME (auto, swift, rust, go, python, node)")
        }
        let destination = try configuration.writeNew(at: directory, agent: agent)
        print("Created \(destination.path)")
    }

    static func stopCommand(args: [String], directory: URL, runner: Runner) async throws {
        guard args.count == 1 else { throw AgentError.message("stop takes no options") }
        try await runner.stopAsync(at: directory)
        print("Cancellation requested.")
    }

    static func cleanCommand(args rawArgs: [String], directory: URL, runner: Runner) async throws {
        let (format, remaining) = try CLIOptions.extractFormat(from: Array(rawArgs.dropFirst()))
        let dryRun = remaining == ["--dry-run"]
        guard remaining.isEmpty || dryRun else { throw AgentError.message("Use clean [--dry-run] [--format json]") }
        let report = try await runner.cleanAsync(at: directory, dryRun: dryRun)
        if format == .json {
            print(try CLIOptions.encodeJSON(report))
            return
        }
        let total = report.removedWorktrees.count + report.removedArtifacts.count
        if total == 0 {
            print("Workspace state is clean; no abandoned worktrees or artifacts found.")
            return
        }
        let verb = dryRun ? "Would remove" : "Removed"
        for path in report.removedWorktrees { print("\(verb) worktree: \(path)") }
        for path in report.removedArtifacts { print("\(verb) artifact: \(path)") }
        print("\(verb) \(report.removedWorktrees.count) worktree(s) and \(report.removedArtifacts.count) staging artifact(s).")
    }

    static func taskCommand(args rawArgs: [String], directory: URL, agent: AgentDefinition) async throws {
        let args = CLIOptions.normalize(rawArgs)
        guard args.count >= 2, CLICommandSpec.named("task")!.subcommands.contains(args[1]) else {
            throw AgentError.message("Use task list [--format json], task add TITLE [--body TEXT], task retry, or task skip")
        }
        let workspace = try await Workspace.open(at: directory)
        let configuration = try Configuration.load(workspace: workspace, agent: agent)
        switch args[1] {
        case "list":
            let (format, remaining) = try CLIOptions.extractFormat(from: Array(args.dropFirst(2)))
            guard remaining.isEmpty else { throw AgentError.message("Use task list or task list --format json") }
            let snapshot = try TaskQueue.inspect(workspace: workspace, path: configuration.tasks.dir)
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
                workspace: workspace, path: configuration.tasks.dir, reports: configuration.tasks.generateReports,
                templates: agent.templates)
            defer { queue.lock.release() }
            let relative = String(queue.root.path.dropFirst(workspace.root.path.count + 1))
            let filename = try queue.add(title: title, body: body)
            print("Created \(relative)/\(filename).")
        case "retry":
            guard args.count == 2 else { throw AgentError.message("task retry takes no options") }
            let queue = try TaskQueue(
                workspace: workspace, path: configuration.tasks.dir, reports: configuration.tasks.generateReports,
                templates: agent.templates)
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
                workspace: workspace, path: configuration.tasks.dir, reports: configuration.tasks.generateReports,
                templates: agent.templates)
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

    static func completionCommand(
        args: [String], agent: AgentDefinition, sourceUpdateEnabled: Bool, scaffoldingEnabled: Bool = true
    ) throws {
        guard args.count == 2, let shell = ShellCompletion.Shell(rawValue: args[1]) else {
            throw AgentError.message("Use completion <zsh|bash|fish>")
        }
        print(
            ShellCompletion.generate(
                for: shell, executable: agent.executableName, sourceUpdateEnabled: sourceUpdateEnabled,
                scaffoldingEnabled: scaffoldingEnabled))
    }

    static func scheduleCommand(args rawArgs: [String], directory: URL, agent: AgentDefinition) async throws {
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
                    let dayLabel = schedule.days.map { $0.joined(separator: ",") } ?? "daily"
                    print(
                        "\(schedule.id) \(dayLabel) \(schedule.at) for \(schedule.duration) [host local time; created in \(schedule.timezone)] \(schedule.repository)"
                    )
                }
            }
        } else if args.count >= 2 && args[1] == "status" {
            let (format, remaining) = try CLIOptions.extractFormat(from: Array(args.dropFirst(2)))
            guard remaining.count <= 1 else { throw AgentError.message("Use schedule status [ID] [--format json]") }
            let statuses = try await scheduler.statusAsync(id: remaining.first)
            if format == .json {
                print(try CLIOptions.encodeJSON(statuses))
            } else if statuses.isEmpty {
                print("No schedules configured.")
            } else {
                for item in statuses {
                    let state = item.installed ? "installed" : "not installed"
                    let logNote = item.logExists ? "\(item.logBytes) bytes (\(item.logPath))" : "no log yet"
                    print("\(item.id) [\(state)] \(item.schedule) for \(item.duration) — \(logNote)")
                }
            }
        } else if args.count >= 3 && args[1] == "logs" {
            let id = args[2]
            var tail: Int?
            if args.count == 5 && args[3] == "--tail" {
                guard let parsed = Int(args[4]), parsed > 0 else {
                    throw AgentError.message("--tail requires a positive integer")
                }
                tail = parsed
            } else if args.count != 3 {
                throw AgentError.message("Use schedule logs ID [--tail N]")
            }
            let content = try scheduler.logs(id, tail: tail)
            if content.isEmpty { print("No log output yet for schedule \(id).") } else { print(content) }
        } else if args.count == 3 && args[1] == "install" {
            try await scheduler.installAsync(args[2])
            print("Installed native schedule \(args[2]).")
        } else if args.count == 3 && args[1] == "uninstall" {
            try await scheduler.uninstallAsync(args[2])
            print("Uninstalled native schedule \(args[2]).")
        } else if args.count == 3 && args[1] == "remove" {
            try await scheduler.removeAsync(args[2])
            print("Removed schedule \(args[2]).")
        } else if args.count >= 6 && args[1] == "add" {
            guard let executable = Bundle.main.executableURL?.path else {
                throw AgentError.message("Cannot resolve executable path")
            }
            var at: String?
            var duration: String?
            var days: String?
            var mission: String?
            var flow: String?
            var tasks = false
            var count: Int?
            var mode: ExecutionMode?
            var delivery: Delivery?
            var harness: String?
            var envFile: String?
            var reviewer: String?
            var sandbox: SandboxMode?
            var action: GitAction?
            var forge: GitForge?
            var branch: String?
            var base: String?
            var instructions: String?
            var yolo = false
            var skipChecks = false
            let scheduleSpec = CLICommandSpec.named("schedule")!
            let addFlags = scheduleSpec.flagNames(subcommand: "add")
            let addValueOptions = scheduleSpec.valueOptionNames(subcommand: "add")
            let addUsage = "Use schedule add \(scheduleSpec.synopsis(forSubcommand: "add", required: ["--at", "--duration"]))"
            var index = 2
            while index < args.count {
                let option = args[index]
                index += 1
                if addFlags.contains(option) {
                    switch option {
                    case "--tasks": tasks = true
                    case "--yolo": yolo = true
                    case "--skip-checks": skipChecks = true
                    default: break
                    }
                    continue
                }
                guard addValueOptions.contains(option) else { throw AgentError.message("Unknown schedule option: \(option)") }
                guard index < args.count else { throw AgentError.message(addUsage) }
                let value = args[index]
                index += 1
                switch option {
                case "--at": at = value
                case "--duration": duration = value
                case "--days": days = value
                case "--mission": mission = value
                case "--flow": flow = value
                case "--count":
                    guard let parsed = Int(value), parsed > 0 else {
                        throw AgentError.message("--count requires a positive integer")
                    }
                    count = parsed
                case "--mode":
                    guard let parsed = ExecutionMode(rawValue: value) else {
                        throw AgentError.message("--mode must be standard or io")
                    }
                    mode = parsed
                case "--delivery":
                    guard let parsed = Delivery(rawValue: value) else {
                        throw AgentError.message("--delivery must be local or git")
                    }
                    delivery = parsed
                case "--action":
                    guard let parsed = GitAction(rawValue: value) else {
                        throw AgentError.message("--action must be commit, push, pr, or squash")
                    }
                    action = parsed
                case "--forge":
                    guard let parsed = GitForge(rawValue: value) else {
                        throw AgentError.message("--forge must be auto, github, or gitlab")
                    }
                    forge = parsed
                case "--sandbox":
                    guard let parsed = SandboxMode(rawValue: value) else {
                        throw AgentError.message("--sandbox must be off, workspace, strict, or container")
                    }
                    sandbox = parsed
                case "--branch": branch = value
                case "--base": base = value
                case "--instructions": instructions = value
                case "--harness": harness = value
                case "--reviewer": reviewer = value
                case "--env-file": envFile = value
                default: throw AgentError.message("Unknown schedule option: \(option)")
                }
            }
            guard let at, let duration else {
                throw AgentError.message(
                    "Use schedule add --at HH:MM --duration 4h, schedule list, schedule status [ID], schedule logs ID, schedule install ID, schedule uninstall ID, or schedule remove ID"
                )
            }
            let schedule = try await scheduler.addAsync(
                repository: directory, executable: executable, at: at, duration: duration, days: days, mission: mission,
                tasks: tasks, flow: flow, count: count, mode: mode, delivery: delivery, harness: harness, envFile: envFile,
                reviewer: reviewer, sandbox: sandbox, action: action, forge: forge, branch: branch, base: base,
                instructions: instructions, yolo: yolo, skipChecks: skipChecks)
            print(
                "Created \(schedule.id) in \(scheduler.directory.path). Run '\(agent.executableName) schedule install \(schedule.id)' to activate it, or invoke its .sh manually."
            )
        } else {
            throw AgentError.message(
                "Use schedule add --at HH:MM --duration 4h, schedule list, schedule install ID, schedule uninstall ID, or schedule remove ID"
            )
        }
    }

    static func squashCommand(
        args rawArgs: [String], directory: URL, agent: AgentDefinition, runner: Runner, userDirectory: URL? = nil,
        dataDirectory: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws {
        let (format, normalized) = try CLIOptions.extractFormat(from: Array(rawArgs.dropFirst()))
        var branch: String?
        var target: String?
        var message: String?
        var identity: String?
        var harnessName: String?
        var deleteBranch = false
        var trustWorkspace = false
        var ignoreWorkspaceConfig = false
        let squashSpec = CLICommandSpec.named("squash")!
        let squashFlags = squashSpec.flagNames()
        let squashValueOptions = squashSpec.valueOptionNames()
        var index = 0
        while index < normalized.count {
            let token = normalized[index]
            index += 1
            if squashFlags.contains(token) {
                switch token {
                case "--delete-branch": deleteBranch = true
                case "--trust-workspace": trustWorkspace = true
                case "--no-workspace-config": ignoreWorkspaceConfig = true
                default: break
                }
                continue
            }
            guard squashValueOptions.contains(token), let canonical = squashSpec.canonicalName(for: token) else {
                throw AgentError.message("Unknown squash option: \(token). See \(agent.executableName) squash --help.")
            }
            guard index < normalized.count else {
                throw AgentError.message("Missing value for \(token). See \(agent.executableName) squash --help.")
            }
            let value = normalized[index]
            index += 1
            switch canonical {
            case "--branch": branch = value
            case "--into": target = value
            case "--message": message = value
            case "--identity": identity = value
            case "--harness": harnessName = value
            default: break
            }
        }
        let trust = try WorkspaceTrustPolicy.resolve(
            trustWorkspace: trustWorkspace, ignoreWorkspaceConfig: ignoreWorkspaceConfig, environment: environment)
        guard let branch, !branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentError.message("Specify --branch NAME to squash. See \(agent.executableName) squash --help.")
        }
        let workspace = try await Workspace.open(at: directory)
        var configuration = try Configuration.load(
            workspace: workspace, agent: agent, userDirectory: userDirectory,
            includeWorkspaceConfig: trust.includeWorkspaceConfig,
            requireTrustedWorkspaceConfig: trust.requireTrustedWorkspaceConfig)
        let workspaceConfigRisks =
            trust.suppressRiskWarnings
            ? [] : (try Configuration.workspaceConfigRisks(workspace: workspace, agent: agent, userDirectory: userDirectory))
        if format == .text { warnIfWorkspaceConfigHasRisks(workspaceConfigRisks, agent: agent) }
        if let identity { configuration.git.identity = identity }
        if let harnessName { configuration.executor = [harnessName] }
        let result = try await runner.squash(
            at: directory, branch: branch, into: target, message: message, configuration: configuration,
            useHarness: harnessName != nil, deleteBranch: deleteBranch, dataDirectory: dataDirectory,
            onProgress: { line in if format == .text { FileHandle.standardError.write(Data((line + "\n").utf8)) } })
        if format == .json {
            print(try CLIOptions.encodeJSON(result))
        } else {
            print("Squashed \(result.sourceBranch) into \(result.targetBranch) (\(result.commit.prefix(12))).")
            if let subject = result.message.split(separator: "\n").first { print("Commit: \(subject)") }
            if result.deletedSourceBranch { print("Deleted branch \(result.sourceBranch).") }
        }
    }
}
