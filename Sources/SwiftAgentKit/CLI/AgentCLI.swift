import Foundation
import ProcessSupport

/// Shared command handling. The executable owns process termination and build metadata.
public enum AgentCLI {
    static func helpText(agent: AgentDefinition, sourceUpdateEnabled: Bool, scaffoldingEnabled: Bool, help: CLIHelp) -> String {
        let examples =
            help.examples ?? [
                "\(agent.executableName) run --mission documentation --count 3",
                "\(agent.executableName) run --mission release-notes --mode io --count 5",
                "\(agent.executableName) run --prompt mission.md --harness codex",
                "\(agent.executableName) run --prompt mission.md --delivery git --action pr",
                "\(agent.executableName) mission documentation > mission.md",
            ]
        return """
            \(agent.name) — \(help.summary)

            Usage: \(agent.executableName) <command> [options]

            Commands:
              init             \(scaffoldingEnabled ? "Create runtime config (--preset NAME), or an agent package with init NAME" : "Create runtime configuration (--preset NAME)")
            \(sourceUpdateEnabled ? "  update           Update this executable from configured source" : "")
              run              Run a mission in the current workspace
              config           Print effective runtime configuration
              status           Show the latest session and active phase
              history          List recorded workspace iterations
              stop             Request cancellation of the active session
              doctor           Check workspace, mission, harness, and verification
              mission list|NAME List discovered missions with origins, or print Markdown
              task list|add|retry|skip
                               Manage the workspace task queue
              harness          List built-in harness availability
              schedule         Manage generated daily schedule files

            Run options:
              --count N                         Maximum iterations (default: 1)
              --duration DURATION | --until HH:MM
                                                Execution window, e.g. 4h; or local stop time
              --completion-criteria TEXT        Define successful completion for this run
              --mission NAME                    Select a workspace, user, or bundled mission
              --harnesses NAMES                 Rotate harnesses in the given comma-separated order
              --reviewer NAME                   Independently evaluate verified results (optional)
              --format FORMAT                   human (default) or jsonl lifecycle events
              --harness NAME                    codex, claude, pi, opencode, gemini, agy, copilot, ollama, openai, or custom
              --ollama-model NAME               Installed Ollama model with tool support
              --ollama-host URL                 Ollama server URL
              --openai-model NAME               OpenAI-compatible chat model
              --openai-host URL                 OpenAI-compatible base URL (default: https://api.openai.com/v1)
              --openai-key-env NAME             Environment variable holding API key (default: OPENAI_API_KEY)
              --mode MODE                       standard, io, or tasks (default: \(agent.mode.rawValue))
              --action ACTION                   commit, push, or pr (default: \(Configuration(agent: agent).git.action.rawValue))
              --delivery DELIVERY               local or git (default: \(Configuration(agent: agent).delivery.rawValue))
              --branch NAME --base REV           Working branch and starting revision / PR base
              --force                           Adopt an existing target branch from its tip
              --identity VALUE                  \"Name <email>\" or git for configured Git identity
              --prompt PATH                     Use custom mission Markdown (instead of --mission)
              --instructions TEXT               Override configured project guidance
              --skip-checks                     Skip both baseline and verification commands
              --yolo                            Enable permissive harness permissions (Ollama already allows shell commands)

            Config options:
              --prompt                          Print the full prompt with instructions and recent history

            History options:
              --limit N                         Show only the newest N recorded iterations
              --prune N                         Delete older records beyond the newest N

            Init options:
              --preset NAME                     Pre-configure verification/skips (auto, swift, rust, go, python, node)

            Doctor options:
              --check                           Run baseline and verification checks in the workspace

            Task subcommands:
              list                              List pending, active, done, and skipped tasks
              add TITLE [--body TEXT]           Create the next numbered Markdown task in tasks/
              retry                             Move the active wip/ task back to pending
              skip                              Move the active wip/ task to skipped/

            Schedule subcommands:
              add --at HH:MM --duration DURATION [--mission NAME] [--count N] [--mode MODE] [--delivery DELIVERY] [--harness NAME]
                                                Generate a daily schedule (host local time)
              list                              List generated schedules
              remove ID                         Remove schedule files; unload native timers first

            Examples:
            \(examples.map { "  " + $0 }.joined(separator: "\n"))

            Defaults:
              CLI options override workspace and user configuration.
              Harness: auto-detect. Checks: swift test for standard Swift packages;
              otherwise configure verification commands or [] to skip them.
              Local delivery leaves file changes; git delivery commits unless push/pr is selected.
              Ordinary standard directories run directly; failed attempts may leave edits.
              IO preserves input/ and delivers output/.

            Help: --help, -h, help, or <command> --help. Version: --version.
            Docs: \(help.documentationURL)
            State: $XDG_DATA_HOME/\(agent.executableName) (default ~/.local/share/\(agent.executableName)).
            """
    }

    static func overviewText(agent: AgentDefinition, sourceUpdateEnabled: Bool, help: CLIHelp) -> String? {
        guard let overview = help.overview else { return nil }
        let name = agent.executableName
        let examples = help.examples.map { "\n\nExamples:\n" + $0.map { "  " + $0 }.joined(separator: "\n") } ?? ""
        return """
            \(agent.name) — \(help.summary)

            Usage: \(name) <command> [options]

            \(overview)\(examples)

            Inspect: \(name) config, \(name) config --prompt, \(name) status, \(name) history
            Control: \(name) stop, \(name) doctor, \(name) harness, \(name) mission, \(name) task, \(name) schedule
            Setup: \(name) init\(sourceUpdateEnabled ? ", " + name + " update" : "")

            Full command and option reference: \(name) run --help
            Version: \(name) --version
            Docs: \(help.documentationURL)
            """
    }

    /// Pass the generic product’s release version to opt into developer project scaffolding.
    /// Specialized products should leave scaffoldingVersion nil.
    public static func run(
        agent: AgentDefinition, arguments: [String] = Array(CommandLine.arguments.dropFirst()), version: String? = nil,
        sourceUpdate: SourceUpdateConfiguration? = nil, scaffoldingVersion: String? = nil, help: CLIHelp = CLIHelp()
    ) -> Int32 {
        let overview = overviewText(agent: agent, sourceUpdateEnabled: sourceUpdate != nil, help: help)
        let help = helpText(
            agent: agent, sourceUpdateEnabled: sourceUpdate != nil, scaffoldingEnabled: scaffoldingVersion != nil, help: help)

        if let scaffoldingVersion, arguments.first == "init", arguments.count > 1, arguments[1] != "--preset" {
            if arguments == ["init", "--help"] {
                print(Scaffolding.help);
                return 0
            }
            do {
                let destination = try Scaffolding.generate(
                    arguments: Array(arguments.dropFirst()), version: scaffoldingVersion,
                    directory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath), templates: agent.templates)
                print(
                    "Created \(destination.path). Edit Sources/\(arguments[1])/prompt.md, then build with swift build --package-path \(destination.path)."
                )
                return 0
            } catch {
                FileHandle.standardError.write(Data("\(agent.executableName) init: \(error)\n".utf8))
                return 1
            }
        }
        CLISignals.install()
        return ExecutionContext.$isRequested.withValue({ CLISignals.requested != 0 }) {
            execute(
                agent: agent, arguments: arguments, version: version, sourceUpdate: sourceUpdate,
                scaffoldingVersion: scaffoldingVersion, overview: overview, help: help)
        }
    }

    private static func execute(
        agent: AgentDefinition, arguments: [String], version: String?, sourceUpdate: SourceUpdateConfiguration?,
        scaffoldingVersion: String?, overview: String?, help: String
    ) -> Int32 {
        var structuredOutput = false
        var eventSessionID = UUID().uuidString.lowercased()
        func writeEvent(_ event: ExecutionEvent) {
            eventSessionID = event.sessionID
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            if let data = try? encoder.encode(event) {
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data([0x0a]))
            }
        }
        do {
            let args = arguments
            let commands = [
                "update", "init", "run", "config", "status", "history", "stop", "doctor", "harness", "mission", "task",
                "schedule",
            ]
            let commandHelp =
                args.last == "--help"
                && ((args.count == 2 && commands.contains(args[0]))
                    || (args.count == 3 && args[0] == "task" && ["list", "add", "retry", "skip"].contains(args[1]))
                    || (args.count == 3 && args[0] == "schedule" && ["add", "list", "remove"].contains(args[1])))
            if args.isEmpty || args == ["--help"] || args == ["-h"] || args == ["help"] || commandHelp {
                print(commandHelp ? help : (overview ?? help))
                if scaffoldingVersion != nil && (commandHelp || overview == nil) {
                    print("Agent packages: \(agent.executableName) init --help")
                }
            } else if args == ["--version"] {
                print(version ?? agent.name)
            } else {
                let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                let runner = Runner(agent: agent)
                func warnIfVerificationIsUnset(_ configuration: Configuration) {
                    guard let message = configuration.missingVerificationMessage(at: directory, agent: agent) else { return }
                    FileHandle.standardError.write(Data("Warning: \(message)\n".utf8))
                }
                switch args[0] {
                case "update":
                    guard args.count == 1 else { throw AgentError.message("update takes no options") }
                    guard let executable = Bundle.main.executableURL else {
                        throw AgentError.message("Cannot resolve executable path")
                    }
                    if let sourceUpdate {
                        try SourceUpdater(configuration: sourceUpdate, agent: agent).update(executable: executable) {
                            print($0)
                        }
                    } else {
                        throw AgentError.message("Self-update is unavailable for this agent; rebuild from its source package")
                    }
                case "init":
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
                case "mission":
                    guard args.count == 2 else { throw AgentError.message("Use mission list or mission NAME") }
                    let workspace = try Workspace(at: directory)
                    if args[1] != "list" {
                        let mission = try Missions.named(args[1], workspace: workspace, agent: agent)
                        FileHandle.standardError.write(
                            Data(
                                "Mission: \(mission.name) [\(mission.origin)]\(mission.sourcePath.map { " " + $0 } ?? "")\n"
                                    .utf8))
                        print(mission.markdown)
                    } else {
                        for mission in try Missions.discover(workspace: workspace, agent: agent) {
                            print("\(mission.name) [\(mission.origin)]: \(mission.summary)")
                        }
                    }
                case "task":
                    guard args.count >= 2, ["list", "add", "retry", "skip"].contains(args[1]) else {
                        throw AgentError.message("Use task list, task add TITLE [--body TEXT], task retry, or task skip")
                    }
                    let workspace = try Workspace(at: directory)
                    let configuration = try Configuration.load(workspace: workspace, agent: agent)
                    switch args[1] {
                    case "list":
                        guard args.count == 2 else { throw AgentError.message("task list takes no options") }
                        let snapshot = try TaskQueue.inspect(workspace: workspace, path: configuration.tasks.path)
                        let relative = String(snapshot.root.path.dropFirst(workspace.root.path.count + 1))
                        for name in snapshot.active { print("[active] \(relative)/wip/\(name)") }
                        for name in snapshot.pending { print("[pending] \(relative)/\(name)") }
                        for name in snapshot.done { print("[done] \(relative)/done/\(name)") }
                        for name in snapshot.skipped { print("[skipped] \(relative)/skipped/\(name)") }
                        if snapshot.active.isEmpty && snapshot.pending.isEmpty && snapshot.done.isEmpty
                            && snapshot.skipped.isEmpty
                        {
                            print("No tasks in \(relative)/.")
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
                            workspace: workspace, path: configuration.tasks.path, reports: configuration.tasks.reports,
                            templates: agent.templates)
                        defer { queue.lock.release() }
                        let relative = String(queue.root.path.dropFirst(workspace.root.path.count + 1))
                        let filename = try queue.add(title: title, body: body)
                        print("Created \(relative)/\(filename).")
                    case "retry":
                        guard args.count == 2 else { throw AgentError.message("task retry takes no options") }
                        let queue = try TaskQueue(
                            workspace: workspace, path: configuration.tasks.path, reports: configuration.tasks.reports,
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
                            workspace: workspace, path: configuration.tasks.path, reports: configuration.tasks.reports,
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
                case "run":
                    // Recognize output format before loading configuration, including startup failures.
                    // Advance over values so guidance text cannot be mistaken for an option.
                    structuredOutput = Self.detectStructuredFormat(in: args)
                    func report(_ message: String) { if !structuredOutput { print(message) } }
                    var configuration = try Configuration.load(workspace: Workspace(at: directory), agent: agent)
                    var yolo = false
                    var force = false
                    var skipChecks = false
                    var deadline: Date?
                    var options: Set<String> = []
                    var index = 1
                    while index < args.count {
                        let option = args[index]
                        options.insert(option)
                        index += 1
                        if Self.runFlags.contains(option) {
                            switch option {
                            case "--skip-checks": skipChecks = true
                            case "--yolo": yolo = true
                            case "--force": force = true
                            default: break
                            }
                            continue
                        }
                        guard index < args.count else {
                            throw AgentError.message(
                                "Unknown or incomplete option: \(option). See \(agent.executableName) --help.")
                        }
                        let value = args[index]
                        index += 1
                        switch option {
                        case "--format":
                            guard ["human", "jsonl"].contains(value) else {
                                throw AgentError.message("--format must be human or jsonl")
                            }
                            structuredOutput = value == "jsonl"
                        case "--reviewer": configuration.reviewer.harness = value
                        case "--duration", "--until":
                            guard deadline == nil else { throw AgentError.message("Specify only one execution window") }
                            deadline =
                                try option == "--duration"
                                ? Date().addingTimeInterval(ExecutionWindow.duration(value)) : ExecutionWindow.until(value)
                        case "--mode":
                            guard let mode = ExecutionMode(rawValue: value) else {
                                throw AgentError.message("--mode must be standard, io, or tasks")
                            }
                            configuration.mode = mode
                        case "--action":
                            guard let action = GitAction(rawValue: value) else {
                                throw AgentError.message("--action must be commit, push, or pr")
                            }
                            configuration.git.action = action
                        case "--delivery":
                            guard let delivery = Delivery(rawValue: value) else {
                                throw AgentError.message("--delivery must be local or git")
                            }
                            configuration.delivery = delivery
                        case "--branch": configuration.git.branch = value
                        case "--base": configuration.git.base = value
                        case "--prompt":
                            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                                throw AgentError.message("--prompt requires a nonempty path")
                            }
                            configuration.prompt = URL(fileURLWithPath: value, relativeTo: directory).standardizedFileURL.path
                        case "--instructions": configuration.instructions = value
                        case "--identity": configuration.git.identity = value
                        case "--ollama-model": configuration.harness.ollama.model = value
                        case "--ollama-host": configuration.harness.ollama.host = value
                        case "--openai-model": configuration.harness.openai.model = value
                        case "--openai-host": configuration.harness.openai.baseURL = value
                        case "--openai-key-env": configuration.harness.openai.apiKeyEnv = value
                        case "--completion-criteria": configuration.mission.completionCriteria = value
                        case "--mission":
                            configuration.mission.name = value;
                            configuration.prompt = nil
                        case "--harnesses": configuration.harness.rotation = value.components(separatedBy: ",")
                        case "--harness":
                            configuration.harness.name = value;
                            configuration.harness.rotation = nil
                        case "--count":
                            guard let count = Int(value), count > 0 else {
                                throw AgentError.message("--count requires a positive integer")
                            }
                            configuration.limits.maxIterations = count
                        default:
                            throw AgentError.message(
                                "Unknown or incomplete option: \(option). See \(agent.executableName) --help.")
                        }
                    }
                    guard !(options.contains("--mission") && options.contains("--prompt")),
                        !(options.contains("--harness") && options.contains("--harnesses"))
                    else { throw AgentError.message("Choose --mission or --prompt, and --harness or --harnesses") }
                    if !skipChecks { warnIfVerificationIsUnset(configuration) }
                    if yolo { report("YOLO mode enabled.") }
                    let request = RunRequest(
                        directory: directory, configuration: configuration, deadline: deadline, force: force,
                        skipChecks: skipChecks, yolo: yolo)
                    let result = try runner.execute(
                        request, onEvent: { event in if structuredOutput { writeEvent(event) } },
                        onHarnessesSelected: { names in
                            report(
                                "Harnesses: \(names.joined(separator: ", ")). Up to \(configuration.limits.maxIterations) iterations…"
                            )
                        }, onProgress: { message in FileHandle.standardError.write(Data((message + "\n").utf8)) }
                    ) { record in
                        report(
                            "\(record.outcome) on \(record.branch)\(record.commit.map { " (\($0))" } ?? "") [\(record.harness)]"
                        )
                        if let checkout = record.checkout,
                            record.delivery == .local && !record.paths.isEmpty && record.succeeded
                        {
                            report("Changes left in \(checkout)")
                        }
                        if let url = record.pullRequest { report("Pull request: \(url)") }
                        if let finished = record.finished {
                            let phases = [
                                "Setup", "Baseline", "Harness", "Review", "Verification", "Independent review", "Publication",
                                "Cleanup",
                            ]
                            let timings = phases.compactMap { phase in
                                record.phaseSeconds[phase].map { "\(phase): \(String(format: "%.1fs", $0))" }
                            }
                            report(
                                "Time: \(String(format: "%.1fs", finished.timeIntervalSince(record.started))) (\(timings.joined(separator: ", ")))"
                            )
                        }
                        if let review = record.review {
                            report("Review [\(review.harness)]: \(review.outcome) — \(review.reason)")
                        }
                        if let detail = record.detail { report(detail) }
                    }
                    guard CLISignals.requested == 0, result.stopReason != .cancelled else { return 130 }
                    let records = result.records
                    guard let record = records.last else {
                        report(
                            result.stopReason == .queueEmpty
                                ? "No tasks remain." : "Execution window ended before an iteration started.")
                        return 0
                    }
                    let changes = records.filter { $0.succeeded && !$0.paths.isEmpty }.count
                    let failures = records.filter { !$0.succeeded || $0.terminal }.count
                    report("Completed \(records.count) iteration(s): \(changes) change(s), \(failures) failure(s).")
                    if record.outcome == "completed", !record.terminal {
                        report(configuration.mode == .tasks ? "Task completed." : "Mission completed.")
                    }
                    if records.count < configuration.limits.maxIterations {
                        switch result.stopReason {
                        case .saturationLimit:
                            report(
                                "Stopped after \(configuration.limits.saturationLimit) consecutive attempts without a candidate."
                            )
                        case .failureLimit: report("Stopped after \(configuration.limits.failureLimit) consecutive failures.")
                        default: break
                        }
                    }
                    if record.terminal { return 1 }
                    if !record.succeeded { return 1 }
                case "schedule":
                    let scheduler = try Scheduler(agent: agent)
                    if args == ["schedule", "list"] {
                        for schedule in try scheduler.list() {
                            print(
                                "\(schedule.id) daily \(schedule.at) for \(schedule.duration) [host local time; created in \(schedule.timezone)] \(schedule.repository)"
                            )
                        }
                    } else if args.count == 3 && args[1] == "remove" {
                        try scheduler.remove(args[2])
                        print("Removed schedule files. Unload any installed native timer first; see README.")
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
                        var index = 2
                        while index < args.count {
                            let option = args[index]
                            index += 1
                            guard index < args.count else {
                                throw AgentError.message(
                                    "Use schedule add --at HH:MM --duration 4h [--mission NAME] [--count N] [--mode MODE] [--delivery DELIVERY] [--harness NAME]"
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
                            default: throw AgentError.message("Unknown schedule option: \(option)")
                            }
                        }
                        guard let at, let duration else {
                            throw AgentError.message(
                                "Use schedule add --at HH:MM --duration 4h, schedule list, or schedule remove ID")
                        }
                        let schedule = try scheduler.add(
                            repository: directory, executable: executable, at: at, duration: duration, mission: mission,
                            count: count, mode: mode, delivery: delivery, harness: harness)
                        print(
                            "Created \(schedule.id) in \(scheduler.directory.path). Install its native scheduler file or invoke its .sh manually; see README."
                        )
                    } else {
                        throw AgentError.message(
                            "Use schedule add --at HH:MM --duration 4h, schedule list, or schedule remove ID")
                    }
                case "stop":
                    guard args.count == 1 else { throw AgentError.message("stop takes no options") }
                    try runner.stop(at: directory)
                    print("Cancellation requested.")
                case "config":
                    guard args == ["config"] || args == ["config", "--prompt"] else {
                        throw AgentError.message("Use config or config --prompt")
                    }
                    if args == ["config", "--prompt"] {
                        print(try runner.prompt(at: directory))
                        break
                    }
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    print(
                        String(
                            decoding: try encoder.encode(
                                Configuration.load(workspace: Workspace(at: directory), agent: agent).effective(agent: agent)),
                            as: UTF8.self))
                case "harness":
                    guard args.count == 1 else { throw AgentError.message("harness takes no options") }
                    let configuration: Configuration
                    if let repository = try? Workspace(at: directory) {
                        configuration = try Configuration.load(workspace: repository, agent: agent)
                    } else {
                        configuration = Configuration(agent: agent)
                    }
                    for adapter in Harnesses.builtins(yolo: false, configuration: configuration) {
                        do {
                            try adapter.detect(in: directory)
                            print("\(adapter.name): available")
                        } catch { print("\(adapter.name): unavailable (\(error))") }
                    }
                case "doctor":
                    let runChecks = args == ["doctor", "--check"]
                    guard args == ["doctor"] || runChecks else { throw AgentError.message("Use doctor or doctor --check") }
                    let diagnostics = try runner.diagnose(at: directory)
                    let configuration = diagnostics.configuration
                    warnIfVerificationIsUnset(configuration)
                    func describe(_ commands: [String]?) -> String? {
                        commands.map { $0.isEmpty ? "skipped" : $0.joined(separator: "; ") }
                    }
                    print(
                        "Workspace (\(diagnostics.isGit ? "Git" : "ordinary directory")) and mission OK. Harnesses: \(diagnostics.harnesses.joined(separator: ", ")). Baseline: \(describe(configuration.baseline) ?? "same as verification"). Verification: \(describe(configuration.verification) ?? (!configuration.verificationCommands(at: directory).isEmpty ? "swift test (automatic)" : "skipped"))"
                    )
                    if runChecks {
                        let checkResults = try runner.diagnoseChecks(at: directory, configuration: configuration)
                        for item in checkResults.baseline { print("[baseline] \(item.command): exit \(item.status)") }
                        for item in checkResults.verification { print("[verification] \(item.command): exit \(item.status)") }
                        if (checkResults.baseline + checkResults.verification).contains(where: { $0.status != 0 }) { return 1 }
                    }
                case "history":
                    var limit: Int?
                    var pruneCount: Int?
                    if args.count == 3, args[1] == "--limit" {
                        guard let value = Int(args[2]), value > 0 else {
                            throw AgentError.message("--limit requires a positive integer")
                        }
                        limit = value
                    } else if args.count == 3, args[1] == "--prune" {
                        guard let value = Int(args[2]), value >= 0 else {
                            throw AgentError.message("--prune requires a non-negative integer")
                        }
                        pruneCount = value
                    } else if args.count != 1 {
                        throw AgentError.message("Use history, history --limit N, or history --prune N")
                    }
                    if let pruneCount {
                        let removed = try runner.pruneHistory(at: directory, keeping: pruneCount)
                        print("Pruned \(removed) historical record(s).")
                    } else {
                        for record in try runner.history(at: directory, limit: limit) {
                            print(
                                "\(record.started) \(record.outcome) \(record.branch) \(record.commit ?? "") [\(record.harness)] [\(record.id)]\(record.review.map { " [review: " + $0.outcome + "]" } ?? "")"
                            )
                        }
                    }
                case "status":
                    guard args.count == 1 else { throw AgentError.message("status takes no options") }
                    if let record = try runner.status(at: directory) {
                        print(
                            "Session: \(record.sessionID)\nBranch: \(record.branch)\nOutcome: \(record.outcome)\nHarness: \(record.harness)"
                        )
                        print(
                            "Delivery: \(record.delivery.rawValue). Mode: \(record.mode.rawValue). Git action: \(record.gitAction?.rawValue ?? "none")"
                        )
                        if let checkout = record.checkout { print("Checkout: \(checkout)") }
                        if let url = record.pullRequest { print("Pull request: \(url)") }
                        if let taskPath = record.taskPath { print("Task: \(taskPath)") }
                        if let review = record.review {
                            print("Review [\(review.harness)]: \(review.outcome) — \(review.reason)")
                        }
                        if let phase = record.phase { print("Phase: \(phase)") }
                        if let commit = record.commit { print("Commit candidate: \(commit)") }
                        if let detail = record.detail { print(detail) }
                    } else {
                        print("No \(agent.name) sessions recorded for this repository.")
                    }
                default: throw AgentError.message("Unknown command: \(args[0]). See \(agent.executableName) --help.")
                }
            }
        } catch {
            if structuredOutput {
                writeEvent(
                    ExecutionEvent(
                        type: .failure, sessionID: eventSessionID, workspace: FileManager.default.currentDirectoryPath,
                        outcome: "run_failed"))
            }
            FileHandle.standardError.write(Data("\(agent.executableName): \(error)\n".utf8))
            return 1
        }

        return 0

    }
    private static let runFlags: Set<String> = ["--skip-checks", "--yolo", "--force"]

    static func detectStructuredFormat(in arguments: [String]) -> Bool {
        var index = 1
        var structured = false
        while index < arguments.count {
            let option = arguments[index]
            if option == "--format", index + 1 < arguments.count { structured = arguments[index + 1] == "jsonl" }
            index += runFlags.contains(option) ? 1 : 2
        }
        return structured
    }
}

enum CLISignals {
    static var requested: Int32 {
        get { swift_agent_signal_requested() }
        set { swift_agent_set_signal_requested(newValue) }
    }
    static func install() { swift_agent_install_signals() }
}
