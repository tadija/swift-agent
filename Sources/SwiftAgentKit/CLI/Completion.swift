import Foundation

/// Generates shell completion scripts from AgentCLI's canonical command and option tables.
enum ShellCompletion {
    enum Shell: String, CaseIterable {
        case zsh
        case bash
        case fish
    }

    static func generate(for shell: Shell, executable: String, sourceUpdateEnabled: Bool) -> String {
        var commands = [
            "run", "status", "history", "stop", "config", "doctor", "mission", "task", "harness", "schedule", "init",
            "completion",
        ]
        if sourceUpdateEnabled { commands.append("update") }
        let runOptions = (AgentCLI.runFlags.union(AgentCLI.runValueOptions)).sorted()
        let scheduleSubs = ["add", "list", "status", "logs", "install", "uninstall", "remove"]
        let taskSubs = ["list", "add", "retry", "skip"]
        let missionSubs = ["list"]
        let completionSubs = Shell.allCases.map(\.rawValue)

        switch shell {
        case .bash:
            return """
                _\(executable.replacingOccurrences(of: "-", with: "_"))_completions() {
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
                        run)
                            COMPREPLY=( $(compgen -W "\(runOptions.joined(separator: " ")) --help" -- "${cur}") )
                            ;;
                        schedule)
                            if [[ ${COMP_CWORD} -eq 2 ]]; then
                                COMPREPLY=( $(compgen -W "\(scheduleSubs.joined(separator: " ")) --help" -- "${cur}") )
                            else
                                COMPREPLY=( $(compgen -W "--at --duration --days --mission --count --mode --delivery --harness --env-file --tail --format --help" -- "${cur}") )
                            fi
                            ;;
                        task)
                            COMPREPLY=( $(compgen -W "\(taskSubs.joined(separator: " ")) --body --format --help" -- "${cur}") )
                            ;;
                        mission)
                            COMPREPLY=( $(compgen -W "\(missionSubs.joined(separator: " ")) --format --help" -- "${cur}") )
                            ;;
                        completion)
                            COMPREPLY=( $(compgen -W "\(completionSubs.joined(separator: " ")) --help" -- "${cur}") )
                            ;;
                        *)
                            COMPREPLY=( $(compgen -W "--format --help" -- "${cur}") )
                            ;;
                    esac
                }
                complete -F _\(executable.replacingOccurrences(of: "-", with: "_"))_completions \(executable)
                """
        case .zsh:
            let commandSpecs = commands.map { "'\($0)'" }.joined(separator: " ")
            let runSpecs = runOptions.map { "'\($0)'" }.joined(separator: " ")
            return """
                #compdef \(executable)
                _\(executable.replacingOccurrences(of: "-", with: "_"))() {
                    local -a commands run_opts schedule_subs task_subs completion_subs
                    commands=(\(commandSpecs))
                    run_opts=(\(runSpecs) '--help')
                    schedule_subs=(\(scheduleSubs.map { "'\($0)'" }.joined(separator: " ")))
                    task_subs=(\(taskSubs.map { "'\($0)'" }.joined(separator: " ")))
                    completion_subs=(\(completionSubs.map { "'\($0)'" }.joined(separator: " ")))
                    if (( CURRENT == 2 )); then
                        _describe 'command' commands
                        return
                    fi
                    case "${words[2]}" in
                        run) _values 'option' $run_opts ;;
                        schedule)
                            if (( CURRENT == 3 )); then
                                _describe 'subcommand' schedule_subs
                            else
                                _values 'option' '--at' '--duration' '--days' '--mission' '--count' '--mode' '--delivery' '--harness' '--env-file' '--tail' '--format' '--help'
                            fi
                            ;;
                        task) _describe 'subcommand' task_subs ;;
                        mission) _values 'subcommand' 'list' '--format' '--help' ;;
                        completion) _describe 'shell' completion_subs ;;
                        *) _values 'option' '--format' '--help' ;;
                    esac
                }
                compdef _\(executable.replacingOccurrences(of: "-", with: "_")) \(executable)
                """
        case .fish:
            var lines: [String] = []
            for cmd in commands { lines.append("complete -c \(executable) -n '__fish_use_subcommand' -a '\(cmd)'") }
            for opt in runOptions {
                let flag = String(opt.dropFirst(2))
                lines.append("complete -c \(executable) -n '__fish_seen_subcommand_from run' -l '\(flag)'")
            }
            for sub in scheduleSubs {
                lines.append("complete -c \(executable) -n '__fish_seen_subcommand_from schedule' -a '\(sub)'")
            }
            for sub in taskSubs { lines.append("complete -c \(executable) -n '__fish_seen_subcommand_from task' -a '\(sub)'") }
            for sub in completionSubs {
                lines.append("complete -c \(executable) -n '__fish_seen_subcommand_from completion' -a '\(sub)'")
            }
            return lines.joined(separator: "\n")
        }
    }
}
