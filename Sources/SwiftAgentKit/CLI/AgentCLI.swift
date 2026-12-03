import Foundation

/// Shared command handling. The executable owns process termination and build metadata.
public enum AgentCLI {
    static func helpText(agent: AgentDefinition, sourceUpdateEnabled: Bool, scaffoldingEnabled: Bool, help: CLIHelp) -> String {
        let examples =
            help.examples ?? [
                "\(agent.executableName) run --mission documentation --count 3",
                "\(agent.executableName) run --mission release-notes --layout io --count 5",
                "\(agent.executableName) run --prompt mission.md --harness codex",
                "\(agent.executableName) run --prompt mission.md --mode git --action pr",
                "\(agent.executableName) missions documentation > mission.md",
            ]
        return """
            \(agent.name) — \(help.summary)

            Usage: \(agent.executableName) <command> [options]

            Commands:
              init             \(scaffoldingEnabled ? "Create runtime config, or an agent package with init NAME" : "Create runtime configuration")
            \(sourceUpdateEnabled ? "  update           Update this executable from configured source" : "")
              run              Run a mission in the current workspace
              config           Print effective runtime configuration
              status           Show the latest session and active phase
              history          List recorded workspace iterations
              stop             Request cancellation of the active session
              doctor           Check workspace, mission, harness, and verification
              missions [NAME]  List discovered missions with origins, or print Markdown
              harnesses        List built-in harness availability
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
              --harness NAME                    codex, claude, pi, opencode, gemini, ollama, or custom
              --ollama-model NAME               Installed Ollama model with tool support
              --ollama-host URL                 Ollama server URL
              --layout LAYOUT                   standard, io, or tasks (default: \(agent.defaultLayout.rawValue))
              --action ACTION                   commit, push, or pr (default: \(Configuration(agent: agent).gitAction.rawValue))
              --mode MODE                       local or git (default: \(Configuration(agent: agent).mode.rawValue))
              --branch NAME --base REV           Working branch and starting revision / PR base
              --force                           Adopt an existing target branch from its tip
              --identity VALUE                  \"Name <email>\" or git for configured Git identity
              --prompt PATH                     Use custom mission Markdown (instead of --mission)
              --instructions TEXT               Override configured project guidance
              --skip-checks                     Skip both baseline and verification commands
              --yolo                            Enable permissive mode (Ollama already allows shell commands)

            Config options:
              --prompt                          Print the full prompt with instructions and recent history

            Schedule subcommands:
              add --at HH:MM --duration DURATION
                                                Generate a daily schedule (host local time)
              list                              List generated schedules
              remove ID                         Remove schedule files; unload native timers first

            Examples:
            \(examples.map { "  " + $0 }.joined(separator: "\n"))

            Defaults:
              CLI options override workspace and user configuration.
              Harness: auto-detect. Checks: swift test for standard Swift packages;
              other Git standard workspaces require verification commands or explicit [].
              Local delivery leaves file changes; git delivery commits unless push/pr is selected.
              Ordinary standard directories run directly; failed attempts may leave edits.
              IO preserves input/ and delivers output/.

            Help: --help, -h, help, or <command> --help. Version: --version.
            Docs: \(help.documentationURL)
            State: $XDG_DATA_HOME/\(agent.stateNamespace) (default ~/.local/share/\(agent.stateNamespace)).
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
            Control: \(name) stop, \(name) doctor, \(name) harnesses, \(name) missions, \(name) schedule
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

        if let scaffoldingVersion, arguments.first == "init", arguments.count > 1 {
            if arguments == ["init", "--help"] {
                print(Scaffolding.help);
                return 0
            }
            do {
                let destination = try Scaffolding.generate(
                    arguments: Array(arguments.dropFirst()), version: scaffoldingVersion,
                    directory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
                print(
                    "Created \(destination.path). Edit Sources/\(arguments[1])/prompt.md, then build with swift build --package-path \(destination.path)."
                )
                return 0
            } catch {
                FileHandle.standardError.write(Data("\(agent.executableName) init: \(error)\n".utf8))
                return 1
            }
        }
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
        Cancellation.install()
        do {
            let args = arguments
            let commands = [
                "update", "init", "run", "config", "status", "history", "stop", "doctor", "harnesses", "missions", "schedule",
            ]
            let commandHelp =
                args.last == "--help"
                && ((args.count == 2 && commands.contains(args[0]))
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
                    guard args.count == 1 else { throw AgentError.message("init takes no options") }
                    let destination = directory.appendingPathComponent("\(agent.executableName).json")
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    var data = try encoder.encode(Configuration(agent: agent))
                    data.append(0x0A)
                    try data.write(to: destination, options: .withoutOverwriting)
                    print("Created \(destination.path)")
                case "missions":
                    guard args.count <= 2 else { throw AgentError.message("Use missions [NAME]") }
                    let workspace = try Workspace(at: directory)
                    if args.count == 2 {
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
                case "run":
                    // Recognize output format before loading configuration, including startup failures.
                    // Advance over values so guidance text cannot be mistaken for an option.
                    var optionIndex = 1
                    while optionIndex < args.count {
                        let option = args[optionIndex]
                        if option == "--format", optionIndex + 1 < args.count {
                            structuredOutput = args[optionIndex + 1] == "jsonl"
                        }
                        optionIndex += ["--skip-checks", "--yolo", "--force"].contains(option) ? 1 : 2
                    }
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
                        switch option {
                        case "--skip-checks":
                            skipChecks = true;
                            continue
                        case "--yolo":
                            yolo = true;
                            continue
                        case "--force":
                            force = true;
                            continue
                        default: break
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
                        case "--reviewer": configuration.reviewerHarness = value
                        case "--duration", "--until":
                            guard deadline == nil else { throw AgentError.message("Specify only one execution window") }
                            deadline =
                                try option == "--duration"
                                ? Date().addingTimeInterval(ExecutionWindow.duration(value)) : ExecutionWindow.until(value)
                        case "--layout":
                            guard let layout = WorkspaceLayout(rawValue: value) else {
                                throw AgentError.message("--layout must be standard, io, or tasks")
                            }
                            configuration.layout = layout
                        case "--action":
                            guard let action = GitAction(rawValue: value) else {
                                throw AgentError.message("--action must be commit, push, or pr")
                            }
                            configuration.gitAction = action
                        case "--mode":
                            guard let mode = DeliveryMode(rawValue: value) else {
                                throw AgentError.message("--mode must be local or git")
                            }
                            configuration.mode = mode
                        case "--branch": configuration.gitBranch = value
                        case "--base": configuration.base = value
                        case "--prompt":
                            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                                throw AgentError.message("--prompt requires a nonempty path")
                            }
                            configuration.prompt = URL(fileURLWithPath: value, relativeTo: directory).standardizedFileURL.path
                        case "--instructions": configuration.instructions = value
                        case "--identity": configuration.gitIdentity = value
                        case "--ollama-model": configuration.ollamaModel = value
                        case "--ollama-host": configuration.ollamaHost = value
                        case "--completion-criteria": configuration.completionCriteria = value
                        case "--mission":
                            configuration.missionName = value;
                            configuration.prompt = nil
                        case "--harnesses": configuration.harnesses = value.components(separatedBy: ",")
                        case "--harness":
                            configuration.harness = value;
                            configuration.harnesses = nil
                        case "--count":
                            guard let count = Int(value), count > 0 else {
                                throw AgentError.message("--count requires a positive integer")
                            }
                            configuration.maxIterations = count
                        default:
                            throw AgentError.message(
                                "Unknown or incomplete option: \(option). See \(agent.executableName) --help.")
                        }
                    }
                    guard !(options.contains("--mission") && options.contains("--prompt")),
                        !(options.contains("--harness") && options.contains("--harnesses"))
                    else { throw AgentError.message("Choose --mission or --prompt, and --harness or --harnesses") }
                    let workspace = try Workspace(at: directory)
                    try configuration.validate(workspace: workspace)
                    _ = try configuration.mission(workspace: workspace, agent: agent)
                    let harnesses = try Harnesses.selectAll(configuration: configuration, directory: directory, yolo: yolo)
                    if yolo { report("YOLO mode enabled.") }
                    report(
                        "Harnesses: \(harnesses.map(\.name).joined(separator: ", ")). Up to \(configuration.maxIterations) iterations…"
                    )
                    let records = try runner.runSession(
                        at: directory, configuration: configuration, harnesses: harnesses, deadline: deadline, force: force,
                        skipChecks: skipChecks, onEvent: { event in if structuredOutput { writeEvent(event) } },
                        onProgress: { message in FileHandle.standardError.write(Data((message + "\n").utf8)) }
                    ) { record in
                        report(
                            "\(record.outcome) on \(record.branch)\(record.commit.map { " (\($0))" } ?? "") [\(record.harness)]"
                        )
                        if let checkout = record.checkout, record.mode == .local && !record.paths.isEmpty && record.succeeded {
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
                    guard Cancellation.requested == 0 else { return 130 }
                    guard let record = records.last else {
                        if configuration.layout == .tasks, Cancellation.requested == 0 {
                            report("No tasks remain or the execution window ended.")
                            return 0
                        }
                        if let deadline, Date() >= deadline {
                            report("Execution window ended before an iteration started.")
                            return 0
                        }
                        return 130
                    }
                    let changes = records.filter { $0.succeeded && !$0.paths.isEmpty }.count
                    let failures = records.filter { !$0.succeeded || $0.terminal }.count
                    report("Completed \(records.count) iteration(s): \(changes) change(s), \(failures) failure(s).")
                    if record.outcome == "completed", !record.terminal {
                        report(configuration.layout == .tasks ? "Task completed." : "Mission completed.")
                    }
                    if records.count < configuration.maxIterations && !record.terminal && record.outcome != "completed" {
                        let emptyStreak = records.reversed().prefix { $0.succeeded && $0.paths.isEmpty }.count
                        let failureStreak = records.reversed().prefix { !$0.succeeded }.count
                        if emptyStreak >= configuration.saturationLimit {
                            report("Stopped after \(configuration.saturationLimit) consecutive attempts without a candidate.")
                        }
                        switch record.outcome {
                        case "harness_failed", "verification_failed", "rejected", "review_rejected", "review_failed":
                            if failureStreak >= configuration.failureLimit {
                                report("Stopped after \(configuration.failureLimit) consecutive failures.")
                            }
                        default: break
                        }
                    }
                    if record.outcome == "cancelled" { return 130 }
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
                    } else if args.count == 6 && args[1] == "add" && args[2] == "--at" && args[4] == "--duration" {
                        guard let executable = Bundle.main.executableURL?.path else {
                            throw AgentError.message("Cannot resolve executable path")
                        }
                        let schedule = try scheduler.add(
                            repository: directory, executable: executable, at: args[3], duration: args[5])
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
                case "harnesses":
                    guard args.count == 1 else { throw AgentError.message("harnesses takes no options") }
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
                    guard args.count == 1 else { throw AgentError.message("doctor takes no options") }
                    let repository = try Workspace(at: directory)
                    let configuration = try Configuration.load(workspace: repository, agent: agent)
                    try configuration.validate(workspace: repository)
                    _ = try configuration.mission(workspace: repository, agent: agent)
                    guard
                        !repository.isGit || configuration.layout == .io || configuration.verification != nil
                            || FileManager.default.fileExists(
                                atPath: repository.root.appendingPathComponent("Package.swift").path)
                    else {
                        throw AgentError.message(
                            "No verification configured. Set verification commands in \(agent.executableName).json (or [] to explicitly skip them)."
                        )
                    }
                    let harnesses = try Harnesses.selectAll(configuration: configuration, directory: directory)
                    let reviewer = try Harnesses.selectReviewer(configuration: configuration, directory: directory)
                    try reviewer?.detect(in: directory)
                    for harness in harnesses { try harness.detect(in: directory) }
                    func describe(_ commands: [String]?) -> String? {
                        commands.map { $0.isEmpty ? "skipped" : $0.joined(separator: "; ") }
                    }
                    print(
                        "Workspace (\(repository.isGit ? "Git" : "ordinary directory")) and mission OK. Harnesses: \(harnesses.map(\.name).joined(separator: ", ")). Baseline: \(describe(configuration.baseline) ?? "same as verification"). Verification: \(describe(configuration.verification) ?? "automatic Swift detection; otherwise configure verification")"
                    )
                case "history":
                    guard args.count == 1 else { throw AgentError.message("history takes no options") }
                    for record in try runner.history(at: directory) {
                        print(
                            "\(record.started) \(record.outcome) \(record.branch) \(record.commit ?? "") [\(record.harness)] [\(record.id)]\(record.review.map { " [review: " + $0.outcome + "]" } ?? "")"
                        )
                    }
                case "status":
                    guard args.count == 1 else { throw AgentError.message("status takes no options") }
                    if let record = try runner.status(at: directory) {
                        print(
                            "Session: \(record.sessionID)\nBranch: \(record.branch)\nOutcome: \(record.outcome)\nHarness: \(record.harness)"
                        )
                        print(
                            "Mode: \(record.mode.rawValue). Layout: \(record.layout?.rawValue ?? "standard"). Git action: \(record.gitAction?.rawValue ?? "none")"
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
                        type: "failure", sessionID: eventSessionID, workspace: FileManager.default.currentDirectoryPath,
                        outcome: "run_failed"))
            }
            FileHandle.standardError.write(Data("\(agent.executableName): \(error)\n".utf8))
            return 1
        }

        return 0

    }
}
