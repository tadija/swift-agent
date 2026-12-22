import Foundation
import ProcessSupport
#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

/// Shared command handling. The executable owns process termination and build metadata.
public enum AgentCLI {
    static var allCommands: Set<String> { Set(CLICommandSpec.catalog.map(\.name)) }

    static func helpText(agent: AgentDefinition, sourceUpdateEnabled: Bool, scaffoldingEnabled: Bool, help: CLIHelp) -> String {
        let name = agent.executableName
        let examples =
            help.examples ?? [
                "\(name) run --mission documentation --count 3", "\(name) run --mission review.md --harness codex",
                "\(name) run --mission documentation --delivery git --action pr",
            ]
        let commandLines = CLICommandSpec.specs(
            sourceUpdateEnabled: sourceUpdateEnabled, scaffoldingEnabled: scaffoldingEnabled
        ).map { spec in
            let padded = spec.name.padding(toLength: 17, withPad: " ", startingAt: 0)
            return "  \(padded)\(spec.summary)"
        }
        return """
            \(agent.name) — \(help.summary)

            Usage: \(name) <command> [options]

            Commands:
            \(commandLines.joined(separator: "\n"))

            Examples:
            \(examples.map { "  " + $0 }.joined(separator: "\n"))

            Run '\(name) <command> --help' for options. Use '-C DIR' / '--workspace DIR' to target another directory.
            Version: \(name) --version · Docs: \(help.documentationURL)
            """
    }

    static func commandHelpText(
        for command: String, agent: AgentDefinition, sourceUpdateEnabled: Bool, scaffoldingEnabled: Bool, help: CLIHelp
    ) -> String {
        let name = agent.executableName
        switch command {
        case "run":
            let defaults = Configuration(agent: agent)
            return """
                Usage: \(name) run [options]

                Run a mission in the current workspace.

                Work & iterations:
                  --mission NAME|PATH               Select a workspace, user, or bundled mission, or a Markdown file
                  --tasks                           Work through queued Markdown tasks in tasks/ (combinable with --mission)
                  --instructions TEXT               Override configured project guidance
                  --count N                         Maximum iterations (default: 1; overrides flow stage limit with --flow)
                  --duration DURATION               Execution window, e.g. 4h
                  --until HH:MM                     Local stop time (24-hour HH:MM)
                  --completion TEXT                 Define completion criteria for this run

                Flows:
                  --flow NAME|PATH                  Run a multi-stage flow by name or JSON path (see '\(name) flow list')
                  --stage NAME                      Start a flow at this stage, skipping earlier stages
                  --resume                          Resume an interrupted or stopped flow from its checkpoint

                Harness & review:
                  --harness NAMES                   Built-in, provider, or tool name (comma-separated to rotate; see '\(name) harness')
                  --reviewer NAME                   Independently evaluate verified results (optional)
                  --ollama-model NAME               Installed Ollama model with tool support
                  --ollama-host URL                 Ollama server URL (default: http://127.0.0.1:11434)
                  --openai-model NAME               OpenAI-compatible chat model
                  --openai-host URL                 OpenAI-compatible base URL (default: https://api.openai.com/v1)
                  --openai-key-env NAME             Environment variable holding API key (default: OPENAI_API_KEY)
                  --anthropic-model NAME            Anthropic Messages API model
                  --anthropic-host URL              Anthropic API base URL (default: https://api.anthropic.com/v1)
                  --anthropic-key-env NAME          Environment variable holding API key (default: ANTHROPIC_API_KEY)
                  --gemini-model NAME               Google Gemini API model
                  --gemini-host URL                 Gemini API base URL (default: https://generativelanguage.googleapis.com/v1beta)
                  --gemini-key-env NAME             Environment variable holding API key (default: GEMINI_API_KEY)
                  --yolo                            Enable permissive harness permissions

                Delivery & Git:
                  --delivery DELIVERY               local or git (default: \(defaults.workspace.delivery.rawValue))
                  --action ACTION                   commit, push, pr, or squash (default: \(defaults.git.action.rawValue))
                  --forge FORGE                     auto (default), github (gh), or gitlab (glab) for PR delivery
                  --branch NAME                     Working branch or topic branch (PR/squash)
                  --base REV                        Starting revision for a new branch, or base branch (PR/squash)
                  --force                           Adopt an existing target branch from its tip
                  --identity VALUE                  "Name <email>" or git for configured Git identity

                Workspace & execution:
                  -C, --workspace DIR               Target workspace directory (default: current directory)
                  --mode MODE                       Workspace shape: standard or io (default: \(agent.mode.rawValue))
                  --sandbox MODE                    off (default), workspace, strict, or container sandbox
                  --trust-workspace                 Acknowledge sensitive overrides in workspace config and silence trust warnings
                  --no-workspace-config             Ignore repository-local \(name).json (use user config, defaults, and CLI flags only)
                  --skip-checks                     Skip both baseline and verification commands
                  --verbose                         Print full commit messages or local summaries per iteration
                  --stream                          Stream live harness and model output to stderr
                  --format FORMAT                   text (default) or jsonl lifecycle events

                Defaults:
                  CLI options override workspace and user configuration.
                  Harness: auto-detect. Checks: swift test for Swift packages; configure verification or [] to skip.
                  State: $XDG_DATA_HOME/\(name) (default ~/.local/share/\(name)).
                """
        case "flow":
            return """
                Usage: \(name) flow list [--format text|json]
                       \(name) flow status [--format text|json]
                       \(name) flow NAME

                List discovered multi-stage flows with origins, inspect the latest flow checkpoint, or print a flow's JSON definition.
                Run a flow with '\(name) run --flow NAME [options]' (or '--flow PATH'), and resume an interrupted flow with '--resume'.

                Options:
                  -C, --workspace DIR               Target workspace directory (default: current directory)
                  --format FORMAT                   text (default) or json (for 'flow list' and 'flow status')
                """
        case "squash":
            return """
                Usage: \(name) squash --branch NAME [options]

                Atomically squash-merge a topic branch onto a base branch with a structured commit message.

                Options:
                  -C, --workspace DIR               Target workspace directory (default: current directory)
                  --branch NAME                     Source topic branch to squash (required)
                  --into NAME                       Target base branch (alias: --base; defaults to current branch)
                  --message TEXT                    Explicit commit message (alias: -m; skips AI generation)
                  --harness NAME                    Harness to generate the commit message from the final diff
                  --no-ai                           Use a deterministic commit message without invoking a harness
                  --delete-branch                   Delete the source branch after squashing (if not checked out)
                  --format FORMAT                   text (default) or json
                """
        case "config":
            return """
                Usage: \(name) config [--prompt]

                Print effective runtime configuration, or the full prompt sent to the next iteration.

                Options:
                  -C, --workspace DIR               Target workspace directory (default: current directory)
                  --prompt                          Print the full prompt with instructions and recent history
                """
        case "status":
            return """
                Usage: \(name) status [--format text|json]

                Show the latest recorded session and active phase for the current workspace.

                Options:
                  -C, --workspace DIR               Target workspace directory (default: current directory)
                  --format FORMAT                   text (default) or json
                """
        case "history":
            return """
                Usage: \(name) history [--limit N | --prune N] [--format text|json]

                List or prune recorded workspace iterations.

                Options:
                  -C, --workspace DIR               Target workspace directory (default: current directory)
                  --limit N                         Show only the newest N recorded iterations
                  --prune N                         Delete older records beyond the newest N
                  --format FORMAT                   text (default) or json
                """
        case "logs":
            return """
                Usage: \(name) logs [ITERATION_ID] [--tail N] [--checks]

                Print the saved harness transcript or recorded check output for an iteration.
                Defaults to the latest iteration; accepts a full or prefix iteration ID.

                Options:
                  -C, --workspace DIR               Target workspace directory (default: current directory)
                  --tail N                          Show only the last N lines
                  --checks                          Show baseline and verification check outputs instead of the transcript
                """
        case "stop":
            return """
                Usage: \(name) stop [-C DIR | --workspace DIR]

                Request cancellation of the active session in the target workspace.
                """
        case "doctor":
            return """
                Usage: \(name) doctor [--check] [--format text|json]

                Check workspace, mission, harness, and verification configuration.
                Reports workspace, harness, and check readiness even when no mission is configured.

                Options:
                  -C, --workspace DIR               Target workspace directory (default: current directory)
                  --check                           Run baseline and verification checks in the workspace
                  --format FORMAT                   text (default) or json
                """
        case "mission":
            return """
                Usage: \(name) mission list [--format text|json]
                       \(name) mission NAME

                List discovered missions with origins, or print a mission's Markdown.

                Options:
                  -C, --workspace DIR               Target workspace directory (default: current directory)
                  --format FORMAT                   text (default) or json (for 'mission list')
                """
        case "task":
            return """
                Usage: \(name) task <list|add|retry|skip> [options]

                Manage the workspace task queue.

                Task subcommands:
                  list [--format text|json]        List pending, active, done, and skipped tasks
                  add TITLE [--body TEXT]           Create the next numbered Markdown task in tasks/
                  retry                             Move the active wip/ task back to pending
                  skip                              Move the active wip/ task to skipped/

                Options:
                  -C, --workspace DIR               Target workspace directory (default: current directory)
                """
        case "harness":
            return """
                Usage: \(name) harness [--format text|json]

                List built-in harness and configured custom tool availability in the current workspace.

                Options:
                  -C, --workspace DIR               Target workspace directory (default: current directory)
                  --format FORMAT                   text (default) or json
                """
        case "schedule":
            return """
                Usage: \(name) schedule <add|list|status|logs|install|uninstall|remove> [options]

                Manage generated schedule files and native launchd/systemd timers.

                Schedule subcommands:
                  add --at HH:MM --duration DURATION [--days DAYS] [--mission NAME|PATH] [--tasks] [--flow NAME|PATH] [--count N] [--mode MODE] [--delivery DELIVERY] [--action ACTION] [--forge FORGE] [--branch NAME] [--base REV] [--harness NAME] [--reviewer NAME] [--sandbox MODE] [--instructions TEXT] [--yolo] [--skip-checks] [--env-file PATH]
                                                    Generate a schedule (host local time; days: daily, weekdays, weekends, mon-fri, mon,wed,fri)
                  list [--format text|json]        List generated schedules
                  status [ID] [--format text|json] Show installation status and log info
                  logs ID [--tail N]               Print captured schedule log output
                  install ID                        Install and activate the native launchd/systemd timer
                  uninstall ID                      Deactivate and unload the native launchd/systemd timer
                  remove ID                         Unload any active native timer and remove schedule files

                Options:
                  -C, --workspace DIR               Target workspace directory (default: current directory)
                """
        case "clean":
            return """
                Usage: \(name) clean [--dry-run] [--format text|json]

                Remove abandoned disposable worktrees and temporary staging artifacts for the current workspace.

                Options:
                  -C, --workspace DIR               Target workspace directory (default: current directory)
                  --dry-run                         Report removable worktrees and artifacts without deleting them
                  --format FORMAT                   text (default) or json
                """
        case "completion":
            return """
                Usage: \(name) completion <zsh|bash|fish>

                Print a shell completion script for \(name).
                """
        case "init":
            if scaffoldingEnabled { return Scaffolding.help }
            return """
                Usage: \(name) init [--preset NAME]

                Create runtime workspace configuration (\(name).json).

                Options:
                  -C, --workspace DIR               Target workspace directory (default: current directory)
                  --preset NAME                     Pre-configure verification/skips (auto, swift, rust, go, python, node)
                """
        case "update":
            return """
                Usage: \(name) update

                \(sourceUpdateEnabled ? "Update this executable from its configured source repository." : "Source self-update is not enabled for this executable.")
                """
        default:
            return helpText(
                agent: agent, sourceUpdateEnabled: sourceUpdateEnabled, scaffoldingEnabled: scaffoldingEnabled, help: help)
        }
    }

    static func overviewText(agent: AgentDefinition, sourceUpdateEnabled: Bool, help: CLIHelp) -> String? {
        guard let overview = help.overview else { return nil }
        let name = agent.executableName
        let examples = help.examples.map { "\n\nExamples:\n" + $0.map { "  " + $0 }.joined(separator: "\n") } ?? ""
        return """
            \(agent.name) — \(help.summary)

            Usage: \(name) <command> [options]

            \(overview)\(examples)

            Inspect: \(name) config, \(name) config --prompt, \(name) status, \(name) history, \(name) logs
            Control: \(name) flow, \(name) squash, \(name) stop, \(name) doctor, \(name) harness, \(name) mission, \(name) task, \(name) schedule, \(name) clean
            Setup: \(name) init\(sourceUpdateEnabled ? ", " + name + " update" : "")

            Command options: \(name) <command> --help (e.g. \(name) run --help) · Workspace: -C DIR / --workspace DIR
            Version: \(name) --version · Docs: \(help.documentationURL)
            """
    }

    static func warnIfVerificationIsUnset(_ configuration: Configuration, directory: URL, agent: AgentDefinition) {
        guard let message = configuration.missingVerificationMessage(at: directory, agent: agent) else { return }
        FileHandle.standardError.write(Data("Warning: \(message)\n".utf8))
    }

    static func warnIfWorkspaceConfigHasRisks(_ risks: [WorkspaceConfigRisk], agent: AgentDefinition) {
        guard !risks.isEmpty else { return }
        let list = risks.map(\.setting).joined(separator: ", ")
        FileHandle.standardError.write(
            Data(
                "Warning: Workspace configuration (\(agent.executableName).json) overrides sensitive settings: \(list). Review it before running on untrusted repositories (use --trust-workspace to acknowledge or --no-workspace-config to ignore).\n"
                    .utf8))
    }

    /// Pass the generic product’s release version to opt into developer project scaffolding.
    /// Specialized products should leave scaffoldingVersion nil.
    public static func run(
        agent: AgentDefinition, arguments: [String] = Array(CommandLine.arguments.dropFirst()), version: String? = nil,
        sourceUpdate: SourceUpdateConfiguration? = nil, scaffoldingVersion: String? = nil, help: CLIHelp = CLIHelp()
    ) async -> Int32 {
        let overview = overviewText(agent: agent, sourceUpdateEnabled: sourceUpdate != nil, help: help)
        let fullHelp = helpText(
            agent: agent, sourceUpdateEnabled: sourceUpdate != nil, scaffoldingEnabled: scaffoldingVersion != nil, help: help)

        CLISignals.install()
        let notifier = CancellationNotifier()
        let signalQueue = DispatchQueue(label: "swag.cli.signals")
        var sources: [DispatchSourceSignal] = []
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
            source.setEventHandler {
                CLISignals.requested = sig
                notifier.cancel()
            }
            source.resume()
            sources.append(source)
        }
        defer {
            for source in sources { source.cancel() }
            CLISignals.install()
        }
        return await ExecutionContext.$cancellationNotifier.withValue(notifier) {
            await ExecutionContext.$isRequested.withValue({ CLISignals.requested != 0 }) {
                await execute(
                    agent: agent, arguments: arguments, version: version, sourceUpdate: sourceUpdate,
                    scaffoldingVersion: scaffoldingVersion, overview: overview, help: fullHelp, cliHelp: help)
            }
        }
    }

    static func helpTarget(for args: [String]) -> String? {
        if args.count == 2, args[0] == "help", allCommands.contains(args[1]) { return args[1] }
        guard let last = args.last, last == "--help" || last == "-h" else { return nil }
        if args.count == 2, allCommands.contains(args[0]) { return args[0] }
        if args.count == 3, let spec = CLICommandSpec.catalog.first(where: { $0.name == args[0] }),
            spec.subcommands.contains(args[1])
        {
            return spec.name
        }
        return nil
    }

    private static func execute(
        agent: AgentDefinition, arguments: [String], version: String?, sourceUpdate: SourceUpdateConfiguration?,
        scaffoldingVersion: String?, overview: String?, help: String, cliHelp: CLIHelp
    ) async -> Int32 {
        var structuredOutput = false
        var eventSessionID = UUID().uuidString.lowercased()
        var eventWorkspacePath = FileManager.default.currentDirectoryPath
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
            let (workspaceOption, args) = try CLIOptions.extractWorkspace(from: arguments)
            if args.isEmpty {
                if workspaceOption != nil {
                    throw AgentError.message("Missing command after -C / --workspace. See \(agent.executableName) --help.")
                }
                print(overview ?? help)
                return 0
            }
            if args == ["--help"] || args == ["-h"] || args == ["help"] {
                print(overview ?? help)
                return 0
            }
            if let target = helpTarget(for: args) {
                print(
                    commandHelpText(
                        for: target, agent: agent, sourceUpdateEnabled: sourceUpdate != nil,
                        scaffoldingEnabled: scaffoldingVersion != nil, help: cliHelp))
                return 0
            }
            if workspaceOption == nil, args == ["--version"] {
                print(version ?? agent.name)
                return 0
            }
            if args.first == "run" { structuredOutput = detectStructuredFormat(in: args) }
            if workspaceOption != nil, !CLIOptions.workspaceCommands.contains(args[0]) {
                throw AgentError.message("-C / --workspace is not supported for '\(args[0])'")
            }
            let directory = try CLIOptions.resolveWorkspaceDirectory(workspaceOption)
            eventWorkspacePath = directory.path
            let runner = Runner(agent: agent)
            switch args[0] {
            case "update": try await updateCommand(args: args, agent: agent, sourceUpdate: sourceUpdate)
            case "init":
                if let scaffoldingVersion, args.count > 1, !args[1].hasPrefix("-") {
                    do {
                        let destination = try Scaffolding.generate(
                            arguments: Array(args.dropFirst()), version: scaffoldingVersion, directory: directory,
                            templates: agent.templates)
                        print(
                            "Created \(destination.path). Edit Sources/\(args[1])/prompt.md, then build with swift build --package-path \(destination.path)."
                        )
                        return 0
                    } catch {
                        FileHandle.standardError.write(Data("\(agent.executableName) init: \(error)\n".utf8))
                        return 1
                    }
                }
                try initCommand(args: args, directory: directory, agent: agent)
            case "mission": try await missionCommand(args: args, directory: directory, agent: agent)
            case "task": try await taskCommand(args: args, directory: directory, agent: agent)
            case "run":
                return try await runCommand(
                    args: args, directory: directory, agent: agent, runner: runner, writeEvent: writeEvent,
                    setStructured: { structuredOutput = $0 })
            case "flow": try await flowCommand(args: args, directory: directory, agent: agent, runner: runner)
            case "squash": try await squashCommand(args: args, directory: directory, agent: agent, runner: runner)
            case "schedule": try await scheduleCommand(args: args, directory: directory, agent: agent)
            case "clean": try await cleanCommand(args: args, directory: directory, runner: runner)
            case "completion": try completionCommand(args: args, agent: agent, sourceUpdateEnabled: sourceUpdate != nil)
            case "stop": try await stopCommand(args: args, directory: directory, runner: runner)
            case "config": try await configCommand(args: args, directory: directory, agent: agent, runner: runner)
            case "harness": try await harnessCommand(args: args, directory: directory, agent: agent)
            case "doctor": return try await doctorCommand(args: args, directory: directory, agent: agent, runner: runner)
            case "history": try await historyCommand(args: args, directory: directory, runner: runner)
            case "logs": try await logsCommand(args: args, directory: directory, agent: agent, runner: runner)
            case "status": try await statusCommand(args: args, directory: directory, agent: agent, runner: runner)
            default: throw AgentError.message("Unknown command: \(args[0]). See \(agent.executableName) --help.")
            }
        } catch {
            if structuredOutput {
                writeEvent(
                    ExecutionEvent(
                        type: .failure, sessionID: eventSessionID, workspace: eventWorkspacePath, outcome: "run_failed"))
            }
            FileHandle.standardError.write(Data("\(agent.executableName): \(error)\n".utf8))
            return 1
        }
        return 0
    }
}

enum CLISignals {
    static var requested: Int32 {
        get { swift_agent_signal_requested() }
        set { swift_agent_set_signal_requested(newValue) }
    }
    static func install() { swift_agent_install_signals() }
}
