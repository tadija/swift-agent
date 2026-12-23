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
        guard let spec = CLICommandSpec.named(command, scaffoldingEnabled: scaffoldingEnabled) else {
            return helpText(
                agent: agent, sourceUpdateEnabled: sourceUpdateEnabled, scaffoldingEnabled: scaffoldingEnabled, help: help)
        }
        return spec.renderHelp(agent: agent, sourceUpdateEnabled: sourceUpdateEnabled)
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
            case "completion":
                try completionCommand(
                    args: args, agent: agent, sourceUpdateEnabled: sourceUpdate != nil,
                    scaffoldingEnabled: scaffoldingVersion != nil)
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
