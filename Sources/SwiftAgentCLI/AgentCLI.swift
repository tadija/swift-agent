import Foundation
import SwiftAgent

/// Shared command handling. The executable owns process termination and build metadata.
public enum AgentCLI {
    /// Pass the generic product’s release version to opt into developer project scaffolding.
    /// Specialized products should leave scaffoldingVersion nil.
    public static func run(agent: AgentDefinition, arguments: [String] = Array(CommandLine.arguments.dropFirst()),
                           version: String? = nil, sourceUpdate: SourceUpdateConfiguration? = nil, scaffoldingVersion: String? = nil) -> Int32 {
        let help = """
        \(agent.name) — verified repository improvements.

        Usage: \(agent.executableName) <command> [options]

        Commands:
          init             Create \(agent.executableName).json with all built-in defaults in the current directory
        \(sourceUpdate != nil ? "  update           Update this executable from configured source" : "")
          run              Run isolated improvement iterations
          config           Print effective configuration (global + repository settings)
          status           Show the latest session and active phase
          history          List recorded iterations for this repository
          stop             Request cancellation of the active session
          doctor           Check the repository, harness, and verification configuration
          missions [NAME]  List bundled missions or print one as Markdown
          harnesses        List built-in harness availability
          schedule         Manage generated daily schedule files

        Run options:
          --count N                         Maximum iterations (default: 1)
          --duration DURATION | --until HH:MM
                                            Execution window, e.g. 4h; or local stop time
          --completion-criteria TEXT        Define successful completion for this run
          --mission NAME                    Select a bundled mission (IO missions need --layout io)
          --harnesses NAMES                 Comma-separated ordered round-robin harnesses
          --harness NAME                    codex, claude, pi, opencode, gemini, ollama, or custom
          --ollama-model NAME               Installed Ollama model with tool support
          --ollama-host URL                 Ollama server URL
          --layout LAYOUT                   standard or io (default: \(agent.defaultLayout.rawValue))
          --git-action ACTION               commit, push, or pr (default: \(Configuration(agent: agent).gitAction.rawValue))
          --mode MODE                       local or git (default: \(Configuration(agent: agent).mode.rawValue))
          --branch NAME --base REV           Working branch and starting revision / PR base
          --force                           Adopt an existing target branch from its tip
          --identity VALUE                  \"Name <email>\" or git for configured Git identity
          --prompt PATH                     Replace the mission Markdown for this run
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

        Options override configuration. Built-in commit identity: \(agent.commitIdentity).
        Runs discover Codex, Claude Code, Pi, OpenCode, Gemini, then configured Ollama unless selected.
        Standard Swift packages use swift test automatically. Git standard workspaces otherwise
        require verification commands in \(agent.executableName).json (or [] to skip). IO and ordinary
        non-Swift workspaces default to no checks. Git push and PR require an explicit --git-action.
        Ordinary standard local runs execute directly; unsuccessful iterations may leave edits.
        IO preserves input and delivers only output/. Use Git for stronger isolation and recovery.

        Help and version:
          \(agent.executableName) --help, \(agent.executableName) -h, \(agent.executableName) help        Show this help
          \(agent.executableName) <command> --help               Show this help
          \(agent.executableName) --version                     Show product version

        State: $XDG_DATA_HOME/\(agent.stateNamespace) (default ~/.local/share/\(agent.stateNamespace)).
        """

        if let scaffoldingVersion, arguments.first == "init", arguments.count > 1 {
            if arguments == ["init", "--help"] { print(Scaffolding.help); return 0 }
            do {
                let destination = try Scaffolding.generate(arguments: Array(arguments.dropFirst()), version: scaffoldingVersion,
                    directory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
                print("Created \(destination.path). Edit Sources/\(arguments[1])/prompt.md, then build with swift build --package-path \(destination.path).")
                return 0
            } catch {
                FileHandle.standardError.write(Data("\(agent.executableName) init: \(error)\n".utf8))
                return 1
            }
        }
        Cancellation.install()
        do {
            let args = arguments
            let commands = ["update", "init", "run", "config", "status", "history", "stop", "doctor", "harnesses", "missions", "schedule"]
            let commandHelp = args.last == "--help" && (
                (args.count == 2 && commands.contains(args[0])) ||
                (args.count == 3 && args[0] == "schedule" && ["add", "list", "remove"].contains(args[1]))
            )
            if args.isEmpty || args == ["--help"] || args == ["-h"] || args == ["help"] || commandHelp {
                print(help)
                if scaffoldingVersion != nil { print("\n" + Scaffolding.help) }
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
                        try SourceUpdater(configuration: sourceUpdate, agent: agent).update(executable: executable) { print($0) }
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
                    if args.count == 2 { print(try Missions.named(args[1]).markdown) }
                    else { for mission in Missions.all { print("\(mission.name): \(mission.summary)") } }
                case "run":
                    var configuration = try Configuration.load(workspace: Workspace(at: directory), agent: agent)
                    var yolo = false
                    var force = false
                    var skipChecks = false
                    var deadline: Date?
                    var index = 1
                    while index < args.count {
                        if args[index] == "--skip-checks" {
                            skipChecks = true
                            index += 1
                            continue
                        }
                        if args[index] == "--yolo" {
                            yolo = true
                            index += 1
                            continue
                        }
                        if args[index] == "--force" {
                            force = true
                            index += 1
                            continue
                        }
                        guard ["--completion-criteria", "--mission", "--harnesses", "--layout", "--git-action", "--prompt", "--ollama-model", "--ollama-host", "--instructions", "--identity", "--mode", "--branch", "--base", "--count", "--harness", "--duration", "--until"].contains(args[index]), index + 1 < args.count else {
                            throw AgentError.message("Unknown or incomplete option: \(args[index]). See \(agent.executableName) --help.")
                        }
                        if args[index] == "--duration" {
                            guard deadline == nil else { throw AgentError.message("Specify only one execution window") }
                            deadline = Date().addingTimeInterval(try ExecutionWindow.duration(args[index + 1])) }
                        else if args[index] == "--until" {
                            guard deadline == nil else { throw AgentError.message("Specify only one execution window") }
                            deadline = try ExecutionWindow.until(args[index + 1]) }
                        else if args[index] == "--layout" {
                            guard let layout = WorkspaceLayout(rawValue: args[index + 1]) else { throw AgentError.message("--layout must be standard or io") }
                            configuration.layout = layout
                        }
                        else if args[index] == "--git-action" {
                            guard let action = GitAction(rawValue: args[index + 1]) else { throw AgentError.message("--git-action must be commit, push, or pr") }
                            configuration.gitAction = action
                        }
                        else if args[index] == "--mode" {
                            guard let mode = DeliveryMode(rawValue: args[index + 1]) else { throw AgentError.message("--mode must be local or git") }
                            configuration.mode = mode
                        }
                        else if args[index] == "--branch" { configuration.branch = args[index + 1] }
                        else if args[index] == "--base" { configuration.base = args[index + 1] }
                        else if args[index] == "--prompt" {
                            let path = args[index + 1]
                            guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                                throw AgentError.message("--prompt requires a nonempty path")
                            }
                            configuration.prompt = URL(fileURLWithPath: path, relativeTo: directory).standardizedFileURL.path
                        }
                        else if args[index] == "--instructions" { configuration.instructions = args[index + 1] }
                        else if args[index] == "--identity" { configuration.commitIdentity = args[index + 1] }
                        else if args[index] == "--ollama-model" { configuration.ollamaModel = args[index + 1] }
                        else if args[index] == "--ollama-host" { configuration.ollamaHost = args[index + 1] }
                        else if args[index] == "--completion-criteria" { configuration.completionCriteria = args[index + 1] }
                        else if args[index] == "--mission" { configuration.missionName = args[index + 1]; configuration.prompt = nil }
                        else if args[index] == "--harnesses" { configuration.harnesses = args[index + 1].components(separatedBy: ",") }
                        else if args[index] == "--harness" { configuration.harness = args[index + 1]; configuration.harnesses = nil }
                        else {
                            guard let count = Int(args[index + 1]), count > 0 else { throw AgentError.message("--count requires a positive integer") }
                            configuration.maxIterations = count
                        }
                        index += 2
                    }
                    guard !(args.contains("--mission") && args.contains("--prompt")),
                          !(args.contains("--harness") && args.contains("--harnesses")) else {
                        throw AgentError.message("Choose --mission or --prompt, and --harness or --harnesses")
                    }
                    let workspace = try Workspace(at: directory)
                    try configuration.validate(workspace: workspace)
                    _ = try configuration.mission(workspace: workspace, agent: agent)
                    configuration.protectedPaths.append(agent.executableName + ".json")
                    let harnesses = try Harnesses.selectAll(configuration: configuration, directory: directory, yolo: yolo)
                    if yolo { print("YOLO mode enabled.") }
                    print("Harnesses: \(harnesses.map(\.name).joined(separator: ", ")). Up to \(configuration.maxIterations) iterations…")
                    let records = try runner.runSession(at: directory, configuration: configuration, harnesses: harnesses, deadline: deadline, force: force, skipChecks: skipChecks, onProgress: { message in
                        FileHandle.standardError.write(Data((message + "\n").utf8))
                    }) { record in
                        print("\(record.outcome) on \(record.branch)\(record.commit.map { " (\($0))" } ?? "") [\(record.harness)]")
                        if let checkout = record.checkout, record.mode == .local && !record.paths.isEmpty && record.succeeded { print("Changes left in \(checkout)") }
                        if let url = record.pullRequest { print("Pull request: \(url)") }
                        if let finished = record.finished {
                            let phases = ["Setup", "Baseline", "Harness", "Review", "Verification", "Publication", "Cleanup"]
                            let timings = phases.compactMap { phase in
                                record.phaseSeconds[phase].map { "\(phase): \(String(format: "%.1fs", $0))" }
                            }
                            print("Time: \(String(format: "%.1fs", finished.timeIntervalSince(record.started))) (\(timings.joined(separator: ", ")))")
                        }
                        if let detail = record.detail { print(detail) }
                    }
                    guard Cancellation.requested == 0 else { return 130 }
                    guard let record = records.last else {
                        if let deadline, Date() >= deadline {
                            print("Execution window ended before an iteration started.")
                            return 0
                        }
                        return 130
                    }
                    let changes = records.filter { $0.succeeded && !$0.paths.isEmpty }.count
                    let failures = records.filter { !$0.succeeded || $0.terminal }.count
                    print("Completed \(records.count) iteration(s): \(changes) change(s), \(failures) failure(s).")
                    if record.outcome == "completed" { print("Mission completed.") }
                    if records.count < configuration.maxIterations && !record.terminal && record.outcome != "completed" {
                        let emptyStreak = records.reversed().prefix { $0.succeeded && $0.paths.isEmpty }.count
                        let failureStreak = records.reversed().prefix { !$0.succeeded }.count
                        if emptyStreak >= configuration.saturationLimit {
                            print("Stopped after \(configuration.saturationLimit) consecutive attempts without a candidate.")
                        }
                        switch record.outcome {
                        case "harness_failed", "verification_failed", "rejected":
                            if failureStreak >= configuration.failureLimit {
                                print("Stopped after \(configuration.failureLimit) consecutive failures.")
                            }
                        default:
                            break
                        }
                    }
                    if record.outcome == "cancelled" { return 130 }
                    if record.terminal { return 1 }
                    if !record.succeeded { return 1 }
                case "schedule":
                    let scheduler = try Scheduler(agent: agent)
                    if args == ["schedule", "list"] {
                        for schedule in try scheduler.list() { print("\(schedule.id) daily \(schedule.at) for \(schedule.duration) [host local time; created in \(schedule.timezone)] \(schedule.repository)") }
                    } else if args.count == 3 && args[1] == "remove" {
                        try scheduler.remove(args[2])
                        print("Removed schedule files. Unload any installed native timer first; see README.")
                    } else if args.count == 6 && args[1] == "add" && args[2] == "--at" && args[4] == "--duration" {
                        guard let executable = Bundle.main.executableURL?.path else { throw AgentError.message("Cannot resolve executable path") }
                        let schedule = try scheduler.add(repository: directory, executable: executable, at: args[3], duration: args[5])
                        print("Created \(schedule.id) in \(scheduler.directory.path). Install its native scheduler file or invoke its .sh manually; see README.")
                    } else { throw AgentError.message("Use schedule add --at HH:MM --duration 4h, schedule list, or schedule remove ID") }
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
                    print(String(decoding: try encoder.encode(Configuration.load(workspace: Workspace(at: directory), agent: agent).effective(agent: agent)), as: UTF8.self))
                case "harnesses":
                    guard args.count == 1 else { throw AgentError.message("harnesses takes no options") }
                    let configuration: Configuration
                    if let repository = try? Workspace(at: directory) {
                        configuration = try Configuration.load(workspace: repository, agent: agent)
                    } else { configuration = Configuration(agent: agent) }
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
                    guard !repository.isGit || configuration.layout == .io || configuration.verification != nil || FileManager.default.fileExists(atPath: repository.root.appendingPathComponent("Package.swift").path) else {
                        throw AgentError.message("No verification configured. Set verification commands in \(agent.executableName).json (or [] to explicitly skip them).")
                    }
                    let harnesses = try Harnesses.selectAll(configuration: configuration, directory: directory)
                    for harness in harnesses { try harness.detect(in: directory) }
                    func describe(_ commands: [String]?) -> String? {
                        commands.map { $0.isEmpty ? "skipped" : $0.joined(separator: "; ") }
                    }
                    print("Workspace (\(repository.isGit ? "Git" : "ordinary directory")) and mission OK. Harnesses: \(harnesses.map(\.name).joined(separator: ", ")). Baseline: \(describe(configuration.baseline) ?? "same as verification"). Verification: \(describe(configuration.verification) ?? "automatic Swift detection; otherwise configure verification")")
                case "history":
                    guard args.count == 1 else { throw AgentError.message("history takes no options") }
                    for record in try runner.history(at: directory) {
                        print("\(record.started) \(record.outcome) \(record.branch) \(record.commit ?? "") [\(record.harness)] [\(record.id)]")
                    }
                case "status":
                    guard args.count == 1 else { throw AgentError.message("status takes no options") }
                    if let record = try runner.status(at: directory) {
                        print("Session: \(record.sessionID)\nBranch: \(record.branch)\nOutcome: \(record.outcome)\nHarness: \(record.harness)")
                        print("Mode: \(record.mode.rawValue). Layout: \(record.layout?.rawValue ?? "standard"). Git action: \(record.gitAction?.rawValue ?? "none")")
                        if let checkout = record.checkout { print("Checkout: \(checkout)") }
                        if let url = record.pullRequest { print("Pull request: \(url)") }
                        if let phase = record.phase { print("Phase: \(phase)") }
                        if let commit = record.commit { print("Commit candidate: \(commit)") }
                        if let detail = record.detail { print(detail) }
                    } else { print("No \(agent.name) sessions recorded for this repository.") }
                default: throw AgentError.message("Unknown command: \(args[0]). See \(agent.executableName) --help.")
                }
            }
        } catch {
            FileHandle.standardError.write(Data("\(agent.executableName): \(error)\n".utf8))
            return 1
        }

        return 0

    }
}
