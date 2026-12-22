import Foundation

/// Single declarative command, subcommand, option, and value-hint catalog shared by help routing, help rendering, and completions.
struct CLICommandSpec: Sendable {
    let name: String
    let summary: String
    let subcommands: [String]
    let options: [String]
    let optionValues: [String: [String]]
    let requiresSourceUpdate: Bool

    init(
        name: String, summary: String, subcommands: [String] = [], options: [String] = [],
        optionValues: [String: [String]] = [:], requiresSourceUpdate: Bool = false
    ) {
        self.name = name
        self.summary = summary
        self.subcommands = subcommands
        self.options = options
        self.optionValues = optionValues
        self.requiresSourceUpdate = requiresSourceUpdate
    }

    static var sharedRunOptionValues: [String: [String]] {
        [
            "--mode": ExecutionMode.allCases.map(\.rawValue), "--delivery": Delivery.allCases.map(\.rawValue),
            "--action": GitAction.allCases.map(\.rawValue), "--forge": GitForge.allCases.map(\.rawValue),
            "--sandbox": SandboxMode.allCases.map(\.rawValue), "--mission": Missions.all.map(\.name),
            "--flow": Flows.bundled.map(\.name),
            "--harness": ["codex", "claude", "pi", "opencode", "agy", "copilot", "ollama", "openai", "anthropic", "gemini"],
            "--reviewer": ["codex", "claude", "pi", "opencode", "agy", "copilot", "ollama", "openai", "anthropic", "gemini"],
        ]
    }

    static func catalog(scaffoldingEnabled: Bool = true) -> [CLICommandSpec] {
        var runValues = sharedRunOptionValues
        runValues["--format"] = ["text", "jsonl"]
        var scheduleValues = sharedRunOptionValues
        scheduleValues["--format"] = ["text", "json"]
        scheduleValues["--days"] = ["daily", "weekdays", "weekends", "mon-fri"]
        return [
            CLICommandSpec(
                name: "run", summary: "Run a mission in the current workspace",
                options: Array(AgentCLI.runFlags.union(AgentCLI.runValueOptions).union(["--workspace"])).sorted(),
                optionValues: runValues),
            CLICommandSpec(
                name: "flow", summary: "List flows, inspect flow checkpoint status, or print JSON",
                subcommands: ["list", "status"], options: ["--format", "--workspace"],
                optionValues: ["--format": ["text", "json"]]),
            CLICommandSpec(
                name: "squash", summary: "Squash a topic branch onto its base branch",
                options: [
                    "--branch", "--into", "--base", "--message", "--harness", "--no-ai", "--delete-branch", "--format",
                    "--workspace",
                ], optionValues: ["--harness": sharedRunOptionValues["--harness"] ?? [], "--format": ["text", "json"]]),
            CLICommandSpec(
                name: "status", summary: "Show the latest session and active phase", options: ["--format", "--workspace"],
                optionValues: ["--format": ["text", "json"]]),
            CLICommandSpec(
                name: "history", summary: "List or prune recorded workspace iterations",
                options: ["--limit", "--prune", "--format", "--workspace"], optionValues: ["--format": ["text", "json"]]),
            CLICommandSpec(
                name: "logs", summary: "Print saved transcript or check output for an iteration",
                options: ["--tail", "--checks", "--workspace"]),
            CLICommandSpec(name: "stop", summary: "Request cancellation of the active session", options: ["--workspace"]),
            CLICommandSpec(
                name: "config", summary: "Print effective configuration or next prompt", options: ["--prompt", "--workspace"]),
            CLICommandSpec(
                name: "doctor", summary: "Check workspace, mission, harness, and checks",
                options: ["--check", "--format", "--workspace"], optionValues: ["--format": ["text", "json"]]),
            CLICommandSpec(
                name: "mission", summary: "List discovered missions or print Markdown", subcommands: ["list"],
                options: ["--format", "--workspace"], optionValues: ["--format": ["text", "json"]]),
            CLICommandSpec(
                name: "task", summary: "Manage the workspace task queue", subcommands: ["list", "add", "retry", "skip"],
                options: ["--body", "--format", "--workspace"], optionValues: ["--format": ["text", "json"]]),
            CLICommandSpec(
                name: "harness", summary: "List built-in harness availability", options: ["--format", "--workspace"],
                optionValues: ["--format": ["text", "json"]]),
            CLICommandSpec(
                name: "schedule", summary: "Manage schedules and launchd/systemd timers",
                subcommands: ["add", "list", "status", "logs", "install", "uninstall", "remove"],
                options: [
                    "--at", "--duration", "--days", "--mission", "--tasks", "--flow", "--count", "--mode", "--delivery",
                    "--action", "--forge", "--branch", "--base", "--harness", "--reviewer", "--sandbox", "--instructions",
                    "--yolo", "--skip-checks", "--env-file", "--tail", "--format", "--workspace",
                ], optionValues: scheduleValues),
            CLICommandSpec(
                name: "clean", summary: "Remove abandoned worktrees and staging artifacts",
                options: ["--dry-run", "--format", "--workspace"], optionValues: ["--format": ["text", "json"]]),
            CLICommandSpec(
                name: "completion", summary: "Print zsh, bash, or fish completion script",
                subcommands: ShellCompletion.Shell.allCases.map(\.rawValue)),
            CLICommandSpec(
                name: "init",
                summary: scaffoldingEnabled
                    ? "Create runtime config (--preset), or scaffold an agent package (init NAME)"
                    : "Create runtime configuration (--preset)", options: ["--preset", "--workspace"],
                optionValues: ["--preset": ["auto", "swift", "rust", "go", "python", "node"]]),
            CLICommandSpec(
                name: "update", summary: "Update this executable from configured source", requiresSourceUpdate: true),
        ]
    }

    static var catalog: [CLICommandSpec] { catalog(scaffoldingEnabled: true) }

    static func specs(sourceUpdateEnabled: Bool, scaffoldingEnabled: Bool = true) -> [CLICommandSpec] {
        catalog(scaffoldingEnabled: scaffoldingEnabled).filter { !$0.requiresSourceUpdate || sourceUpdateEnabled }
    }
}

/// Generates shell completion scripts from the canonical `CLICommandSpec` catalog.
enum ShellCompletion {
    enum Shell: String, CaseIterable {
        case zsh
        case bash
        case fish
    }

    static func generate(for shell: Shell, executable: String, sourceUpdateEnabled: Bool) -> String {
        let specs = CLICommandSpec.specs(sourceUpdateEnabled: sourceUpdateEnabled)
        let commands = specs.map(\.name)
        let fnName = "_\(executable.replacingOccurrences(of: "-", with: "_"))"

        switch shell {
        case .bash:
            var cases: [String] = []
            for spec in specs {
                let words = (spec.options + ["--help"]).joined(separator: " ")
                let valueCase: String
                if !spec.optionValues.isEmpty {
                    let branches = spec.optionValues.keys.sorted().map { opt in
                        let vals = spec.optionValues[opt]!.joined(separator: " ")
                        return "                \(opt)) COMPREPLY=( $(compgen -W \"\(vals)\" -- \"${cur}\") ); return 0 ;;"
                    }.joined(separator: "\n")
                    valueCase = """
                                    case "${prev}" in
                        \(branches)
                                    esac
                        """
                } else {
                    valueCase = ""
                }
                let valuePrefix = valueCase.isEmpty ? "" : valueCase + "\n"
                if !spec.subcommands.isEmpty {
                    let subs = (spec.subcommands + ["--help"]).joined(separator: " ")
                    let allWords = (spec.subcommands + spec.options + ["--help"]).joined(separator: " ")
                    cases.append(
                        """
                                \(spec.name))
                        \(valuePrefix)            if [[ ${COMP_CWORD} -eq 2 ]]; then
                                        COMPREPLY=( $(compgen -W "\(subs)" -- "${cur}") )
                                    else
                                        COMPREPLY=( $(compgen -W "\(allWords)" -- "${cur}") )
                                    fi
                                    ;;
                        """)
                } else {
                    cases.append(
                        """
                                \(spec.name))
                        \(valuePrefix)            COMPREPLY=( $(compgen -W "\(words)" -- "${cur}") )
                                    ;;
                        """)
                }
            }
            return """
                \(fnName)_completions() {
                    local cur prev cmd
                    COMPREPLY=()
                    cur="${COMP_WORDS[COMP_CWORD]}"
                    prev="${COMP_WORDS[COMP_CWORD-1]}"
                    cmd="${COMP_WORDS[1]}"
                    if [[ ${COMP_CWORD} -eq 1 ]]; then
                        COMPREPLY=( $(compgen -W "\(commands.joined(separator: " ")) -C --workspace --help --version" -- "${cur}") )
                        return 0
                    fi
                    case "${cmd}" in
                \(cases.joined(separator: "\n"))
                    esac
                }
                complete -F \(fnName)_completions \(executable)
                """
        case .zsh:
            let commandSpecs = specs.map { "'\($0.name):\($0.summary.replacingOccurrences(of: "'", with: ""))'" }.joined(
                separator: " ")
            var cases: [String] = []
            for spec in specs {
                let optList = (spec.options + ["--help"]).map { "'\($0)'" }.joined(separator: " ")
                let valueCase: String
                if !spec.optionValues.isEmpty {
                    let branches = spec.optionValues.keys.sorted().map { opt in
                        let vals = spec.optionValues[opt]!.map { "'\($0)'" }.joined(separator: " ")
                        return "                \(opt)) _values '\(opt.dropFirst(2))' \(vals); return ;;"
                    }.joined(separator: "\n")
                    valueCase = """
                                    case "${words[CURRENT-1]}" in
                        \(branches)
                                    esac
                        """
                } else {
                    valueCase = ""
                }
                let valuePrefix = valueCase.isEmpty ? "" : valueCase + "\n"
                if !spec.subcommands.isEmpty {
                    let subList = spec.subcommands.map { "'\($0)'" }.joined(separator: " ")
                    cases.append(
                        """
                                \(spec.name))
                        \(valuePrefix)            if (( CURRENT == 3 )); then
                                        _values 'subcommand' \(subList) '--help'
                                    else
                                        _values 'option' \(optList)
                                    fi
                                    ;;
                        """)
                } else {
                    cases.append(
                        """
                                \(spec.name))
                        \(valuePrefix)            _values 'option' \(optList)
                                    ;;
                        """)
                }
            }
            return """
                #compdef \(executable)
                \(fnName)() {
                    local -a commands
                    commands=(\(commandSpecs))
                    if (( CURRENT == 2 )); then
                        _describe 'command' commands
                        return
                    fi
                    case "${words[2]}" in
                \(cases.joined(separator: "\n"))
                    esac
                }
                compdef \(fnName) \(executable)
                """
        case .fish:
            var lines: [String] = [
                "complete -c \(executable) -n '__fish_use_subcommand' -s C -l 'workspace' -r -d 'Target workspace directory'"
            ]
            for spec in specs {
                let desc = spec.summary.replacingOccurrences(of: "'", with: "")
                lines.append("complete -c \(executable) -n '__fish_use_subcommand' -a '\(spec.name)' -d '\(desc)'")
                for sub in spec.subcommands {
                    lines.append("complete -c \(executable) -n '__fish_seen_subcommand_from \(spec.name)' -a '\(sub)'")
                }
                for opt in spec.options {
                    let flag = String(opt.dropFirst(2))
                    if let vals = spec.optionValues[opt], !vals.isEmpty {
                        let argList = vals.joined(separator: " ")
                        lines.append(
                            "complete -c \(executable) -n '__fish_seen_subcommand_from \(spec.name)' -l '\(flag)' -x -a '\(argList)'"
                        )
                    } else {
                        lines.append("complete -c \(executable) -n '__fish_seen_subcommand_from \(spec.name)' -l '\(flag)'")
                    }
                }
            }
            return lines.joined(separator: "\n")
        }
    }
}
