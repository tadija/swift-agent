import Foundation

/// Single declarative command, subcommand, and option catalog shared by help routing and shell completion generation.
struct CLICommandSpec: Sendable {
    let name: String
    let subcommands: [String]
    let options: [String]
    let requiresSourceUpdate: Bool

    init(name: String, subcommands: [String] = [], options: [String] = [], requiresSourceUpdate: Bool = false) {
        self.name = name
        self.subcommands = subcommands
        self.options = options
        self.requiresSourceUpdate = requiresSourceUpdate
    }

    static var catalog: [CLICommandSpec] {
        [
            CLICommandSpec(name: "run", options: Array(AgentCLI.runFlags.union(AgentCLI.runValueOptions)).sorted()),
            CLICommandSpec(name: "status", options: ["--format"]),
            CLICommandSpec(name: "history", options: ["--limit", "--prune", "--format"]), CLICommandSpec(name: "stop"),
            CLICommandSpec(name: "config", options: ["--prompt"]),
            CLICommandSpec(name: "doctor", options: ["--check", "--format"]),
            CLICommandSpec(name: "mission", subcommands: ["list"], options: ["--format"]),
            CLICommandSpec(name: "task", subcommands: ["list", "add", "retry", "skip"], options: ["--body", "--format"]),
            CLICommandSpec(name: "harness", options: ["--format"]),
            CLICommandSpec(
                name: "schedule", subcommands: ["add", "list", "status", "logs", "install", "uninstall", "remove"],
                options: [
                    "--at", "--duration", "--days", "--mission", "--count", "--mode", "--delivery", "--harness", "--env-file",
                    "--tail", "--format",
                ]), CLICommandSpec(name: "clean", options: ["--dry-run", "--format"]),
            CLICommandSpec(name: "init", options: ["--preset"]),
            CLICommandSpec(name: "completion", subcommands: ShellCompletion.Shell.allCases.map(\.rawValue)),
            CLICommandSpec(name: "update", requiresSourceUpdate: true),
        ]
    }

    static func specs(sourceUpdateEnabled: Bool) -> [CLICommandSpec] {
        catalog.filter { !$0.requiresSourceUpdate || sourceUpdateEnabled }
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
                if !spec.subcommands.isEmpty {
                    let subs = (spec.subcommands + ["--help"]).joined(separator: " ")
                    let allWords = (spec.subcommands + spec.options + ["--help"]).joined(separator: " ")
                    cases.append(
                        """
                                \(spec.name))
                                    if [[ ${COMP_CWORD} -eq 2 ]]; then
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
                                    COMPREPLY=( $(compgen -W "\(words)" -- "${cur}") )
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
                        COMPREPLY=( $(compgen -W "\(commands.joined(separator: " ")) --help --version" -- "${cur}") )
                        return 0
                    fi
                    case "${cmd}" in
                \(cases.joined(separator: "\n"))
                    esac
                }
                complete -F \(fnName)_completions \(executable)
                """
        case .zsh:
            let commandSpecs = commands.map { "'\($0)'" }.joined(separator: " ")
            var cases: [String] = []
            for spec in specs {
                let optList = (spec.options + ["--help"]).map { "'\($0)'" }.joined(separator: " ")
                if !spec.subcommands.isEmpty {
                    let subList = spec.subcommands.map { "'\($0)'" }.joined(separator: " ")
                    cases.append(
                        """
                                \(spec.name))
                                    if (( CURRENT == 3 )); then
                                        _values 'subcommand' \(subList) '--help'
                                    else
                                        _values 'option' \(optList)
                                    fi
                                    ;;
                        """)
                } else {
                    cases.append("        \(spec.name)) _values 'option' \(optList) ;;")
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
            var lines: [String] = []
            for spec in specs {
                lines.append("complete -c \(executable) -n '__fish_use_subcommand' -a '\(spec.name)'")
                for sub in spec.subcommands {
                    lines.append("complete -c \(executable) -n '__fish_seen_subcommand_from \(spec.name)' -a '\(sub)'")
                }
                for opt in spec.options {
                    let flag = String(opt.dropFirst(2))
                    lines.append("complete -c \(executable) -n '__fish_seen_subcommand_from \(spec.name)' -l '\(flag)'")
                }
            }
            return lines.joined(separator: "\n")
        }
    }
}
