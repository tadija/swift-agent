import Foundation

/// Generates shell completion scripts from the canonical `CLICommandSpec` catalog,
/// including dynamic workspace mission and flow name discovery with bundled fallbacks.
enum ShellCompletion {
    enum Shell: String, CaseIterable {
        case zsh
        case bash
        case fish
    }

    static func generate(
        for shell: Shell, executable: String, sourceUpdateEnabled: Bool, scaffoldingEnabled: Bool = true
    ) -> String {
        let specs = CLICommandSpec.specs(sourceUpdateEnabled: sourceUpdateEnabled, scaffoldingEnabled: scaffoldingEnabled)
        let commands = specs.map(\.name)
        let fnName = "_\(executable.replacingOccurrences(of: "-", with: "_"))"
        let bundledMissions = Missions.all.map(\.name)
        let bundledFlows = Flows.bundled.map(\.name)

        switch shell {
        case .bash:
            var cases: [String] = []
            for spec in specs {
                let words = (spec.options + ["--help"]).joined(separator: " ")
                let valuedOptions = spec.optionSpecs.filter { !$0.values.isEmpty || $0.dynamicValues != nil }
                let valueCase: String
                if !valuedOptions.isEmpty {
                    let branches = valuedOptions.map { opt in
                        let pattern = opt.spellings.joined(separator: "|")
                        switch opt.dynamicValues {
                        case .missions:
                            return
                                "                \(pattern)) COMPREPLY=( $(compgen -W \"$(\(fnName)_missions)\" -- \"${cur}\") ); return 0 ;;"
                        case .flows:
                            return
                                "                \(pattern)) COMPREPLY=( $(compgen -W \"$(\(fnName)_flows)\" -- \"${cur}\") ); return 0 ;;"
                        case .directories:
                            return "                \(pattern)) COMPREPLY=( $(compgen -d -- \"${cur}\") ); return 0 ;;"
                        case nil:
                            let vals = opt.values.joined(separator: " ")
                            return
                                "                \(pattern)) COMPREPLY=( $(compgen -W \"\(vals)\" -- \"${cur}\") ); return 0 ;;"
                        }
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
                if !spec.subcommands.isEmpty || spec.dynamicArguments != nil {
                    let dynamicToken: String? =
                        switch spec.dynamicArguments {
                        case .missions: "$(\(fnName)_missions)"
                        case .flows: "$(\(fnName)_flows)"
                        case .directories, nil: nil
                        }
                    let subParts = spec.subcommands + (dynamicToken.map { [$0] } ?? []) + ["--help"]
                    let subs = subParts.joined(separator: " ")
                    let allWords = (spec.subcommands + spec.options + ["--help"]).joined(separator: " ")
                    cases.append(
                        """
                                \(spec.name))
                        \(valuePrefix)            if [[ ${COMP_CWORD} -eq $((cmd_index + 1)) ]]; then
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
            let fallbackMissions = bundledMissions.joined(separator: " ")
            let fallbackFlows = bundledFlows.joined(separator: " ")
            return """
                \(fnName)_workspace_dir() {
                    local i=1
                    while [[ ${i} -lt ${COMP_CWORD} ]]; do
                        case "${COMP_WORDS[${i}]}" in
                            -C|--workspace)
                                if [[ $((i + 1)) -lt ${COMP_CWORD} ]]; then
                                    printf '%s\\n' "${COMP_WORDS[$((i + 1))]}"
                                    return 0
                                fi
                                ;;
                            --workspace=*)
                                printf '%s\\n' "${COMP_WORDS[${i}]#--workspace=}"
                                return 0
                                ;;
                        esac
                        i=$((i + 1))
                    done
                }
                \(fnName)_missions() {
                    local ws out
                    ws="$(\(fnName)_workspace_dir)"
                    if [[ -n "${ws}" ]]; then
                        out="$(command \(executable) -C "${ws}" mission list 2>/dev/null | awk '{print $1}')"
                    else
                        out="$(command \(executable) mission list 2>/dev/null | awk '{print $1}')"
                    fi
                    if [[ -n "${out}" ]]; then
                        printf '%s\\n' "${out}"
                    else
                        printf '%s\\n' \(fallbackMissions)
                    fi
                }
                \(fnName)_flows() {
                    local ws out
                    ws="$(\(fnName)_workspace_dir)"
                    if [[ -n "${ws}" ]]; then
                        out="$(command \(executable) -C "${ws}" flow list 2>/dev/null | awk '{print $1}')"
                    else
                        out="$(command \(executable) flow list 2>/dev/null | awk '{print $1}')"
                    fi
                    if [[ -n "${out}" ]]; then
                        printf '%s\\n' "${out}"
                    else
                        printf '%s\\n' \(fallbackFlows)
                    fi
                }
                \(fnName)_completions() {
                    local cur prev cmd cmd_index i
                    COMPREPLY=()
                    cur="${COMP_WORDS[COMP_CWORD]}"
                    prev="${COMP_WORDS[COMP_CWORD-1]}"
                    cmd=""
                    cmd_index=1
                    i=1
                    while [[ ${i} -lt ${COMP_CWORD} ]]; do
                        case "${COMP_WORDS[${i}]}" in
                            -C|--workspace)
                                i=$((i + 2))
                                continue
                                ;;
                            --workspace=*)
                                i=$((i + 1))
                                continue
                                ;;
                            *)
                                cmd="${COMP_WORDS[${i}]}"
                                cmd_index=${i}
                                break
                                ;;
                        esac
                    done
                    if [[ -z "${cmd}" ]]; then
                        case "${prev}" in
                            -C|--workspace)
                                COMPREPLY=( $(compgen -d -- "${cur}") )
                                return 0
                                ;;
                        esac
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
                let valuedOptions = spec.optionSpecs.filter { !$0.values.isEmpty || $0.dynamicValues != nil }
                let valueCase: String
                if !valuedOptions.isEmpty {
                    let branches = valuedOptions.map { opt in
                        let pattern = opt.spellings.joined(separator: "|")
                        switch opt.dynamicValues {
                        case .missions:
                            return
                                "                \(pattern)) items=(${(f)\"$(\(fnName)_missions)\"}); _values '\(opt.long.dropFirst(2))' \"${items[@]}\"; return ;;"
                        case .flows:
                            return
                                "                \(pattern)) items=(${(f)\"$(\(fnName)_flows)\"}); _values '\(opt.long.dropFirst(2))' \"${items[@]}\"; return ;;"
                        case .directories: return "                \(pattern)) _files -/; return ;;"
                        case nil:
                            let vals = opt.values.map { "'\($0)'" }.joined(separator: " ")
                            return "                \(pattern)) _values '\(opt.long.dropFirst(2))' \(vals); return ;;"
                        }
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
                if !spec.subcommands.isEmpty || spec.dynamicArguments != nil {
                    let subList = spec.subcommands.map { "'\($0)'" }.joined(separator: " ")
                    let firstArgAction: String
                    switch spec.dynamicArguments {
                    case .missions:
                        firstArgAction =
                            "items=(${(f)\"$(\(fnName)_missions)\"}); _values 'mission' \(subList) \"${items[@]}\" '--help'"
                    case .flows:
                        firstArgAction =
                            "items=(${(f)\"$(\(fnName)_flows)\"}); _values 'flow' \(subList) \"${items[@]}\" '--help'"
                    case .directories, nil: firstArgAction = "_values 'subcommand' \(subList) '--help'"
                    }
                    cases.append(
                        """
                                \(spec.name))
                        \(valuePrefix)            if (( CURRENT == cmd_index + 1 )); then
                                        \(firstArgAction)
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
            let fallbackMissions = bundledMissions.map { "'\($0)'" }.joined(separator: " ")
            let fallbackFlows = bundledFlows.map { "'\($0)'" }.joined(separator: " ")
            return """
                #compdef \(executable)
                \(fnName)_workspace_dir() {
                    local i=2
                    while (( i < CURRENT )); do
                        case "${words[i]}" in
                            -C|--workspace)
                                if (( i + 1 < CURRENT )); then
                                    print -r -- "${words[i+1]}"
                                    return 0
                                fi
                                ;;
                            --workspace=*)
                                print -r -- "${words[i]#--workspace=}"
                                return 0
                                ;;
                        esac
                        (( i++ ))
                    done
                }
                \(fnName)_missions() {
                    local ws out
                    ws="$(\(fnName)_workspace_dir)"
                    if [[ -n "${ws}" ]]; then
                        out="$(command \(executable) -C "${ws}" mission list 2>/dev/null | awk '{print $1}')"
                    else
                        out="$(command \(executable) mission list 2>/dev/null | awk '{print $1}')"
                    fi
                    if [[ -n "${out}" ]]; then
                        print -r -- "${out}"
                    else
                        print -rl -- \(fallbackMissions)
                    fi
                }
                \(fnName)_flows() {
                    local ws out
                    ws="$(\(fnName)_workspace_dir)"
                    if [[ -n "${ws}" ]]; then
                        out="$(command \(executable) -C "${ws}" flow list 2>/dev/null | awk '{print $1}')"
                    else
                        out="$(command \(executable) flow list 2>/dev/null | awk '{print $1}')"
                    fi
                    if [[ -n "${out}" ]]; then
                        print -r -- "${out}"
                    else
                        print -rl -- \(fallbackFlows)
                    fi
                }
                \(fnName)() {
                    local -a commands items
                    local cmd="" cmd_index=2 i=2
                    commands=(\(commandSpecs))
                    while (( i < CURRENT )); do
                        case "${words[i]}" in
                            -C|--workspace)
                                (( i += 2 ))
                                continue
                                ;;
                            --workspace=*)
                                (( i += 1 ))
                                continue
                                ;;
                            *)
                                cmd="${words[i]}"
                                cmd_index=${i}
                                break
                                ;;
                        esac
                    done
                    if [[ -z "${cmd}" ]]; then
                        case "${words[CURRENT-1]}" in
                            -C|--workspace)
                                _files -/
                                return
                                ;;
                        esac
                        _describe 'command' commands
                        return
                    fi
                    case "${cmd}" in
                \(cases.joined(separator: "\n"))
                    esac
                }
                compdef \(fnName) \(executable)
                """
        case .fish:
            let fishFn = "_\(fnName)"
            let fallbackMissions = bundledMissions.joined(separator: " ")
            let fallbackFlows = bundledFlows.joined(separator: " ")
            var lines: [String] = [
                """
                function \(fishFn)_workspace_dir
                    set -l tokens (commandline -opc)
                    set -l i 2
                    while test $i -le (count $tokens)
                        switch $tokens[$i]
                            case -C --workspace
                                set -l next (math $i + 1)
                                if test $next -le (count $tokens)
                                    printf '%s\\n' $tokens[$next]
                                    return 0
                                end
                            case '--workspace=*'
                                printf '%s\\n' (string replace -r '^--workspace=' '' -- $tokens[$i])
                                return 0
                        end
                        set i (math $i + 1)
                    end
                end
                function \(fishFn)_missions
                    set -l ws (\(fishFn)_workspace_dir)
                    set -l items
                    if test -n "$ws"
                        set items (command \(executable) -C "$ws" mission list 2>/dev/null | awk '{print $1}')
                    else
                        set items (command \(executable) mission list 2>/dev/null | awk '{print $1}')
                    end
                    if test (count $items) -gt 0
                        printf '%s\\n' $items
                    else
                        printf '%s\\n' \(fallbackMissions)
                    end
                end
                function \(fishFn)_flows
                    set -l ws (\(fishFn)_workspace_dir)
                    set -l items
                    if test -n "$ws"
                        set items (command \(executable) -C "$ws" flow list 2>/dev/null | awk '{print $1}')
                    else
                        set items (command \(executable) flow list 2>/dev/null | awk '{print $1}')
                    end
                    if test (count $items) -gt 0
                        printf '%s\\n' $items
                    else
                        printf '%s\\n' \(fallbackFlows)
                    end
                end
                """,
                "complete -c \(executable) -n '__fish_use_subcommand' -s C -l 'workspace' -r -d 'Target workspace directory'",
            ]
            for spec in specs {
                let desc = spec.summary.replacingOccurrences(of: "'", with: "")
                lines.append("complete -c \(executable) -n '__fish_use_subcommand' -a '\(spec.name)' -d '\(desc)'")
                for sub in spec.subcommands {
                    lines.append("complete -c \(executable) -n '__fish_seen_subcommand_from \(spec.name)' -a '\(sub)'")
                }
                switch spec.dynamicArguments {
                case .missions:
                    lines.append(
                        "complete -c \(executable) -n '__fish_seen_subcommand_from \(spec.name)' -a '(\(fishFn)_missions)'")
                case .flows:
                    lines.append(
                        "complete -c \(executable) -n '__fish_seen_subcommand_from \(spec.name)' -a '(\(fishFn)_flows)'")
                case .directories, nil: break
                }
                for opt in spec.optionSpecs {
                    let shortPart = opt.short.map { " -s \($0.dropFirst())" } ?? ""
                    let valuePart: String
                    switch opt.dynamicValues {
                    case .missions: valuePart = " -x -a '(\(fishFn)_missions)'"
                    case .flows: valuePart = " -x -a '(\(fishFn)_flows)'"
                    case .directories: valuePart = " -r"
                    case nil:
                        if !opt.values.isEmpty {
                            valuePart = " -x -a '\(opt.values.joined(separator: " "))'"
                        } else if opt.takesValue {
                            valuePart = " -r"
                        } else {
                            valuePart = ""
                        }
                    }
                    lines.append(
                        "complete -c \(executable) -n '__fish_seen_subcommand_from \(spec.name)'\(shortPart) -l '\(opt.long.dropFirst(2))'\(valuePart)"
                    )
                    for alias in opt.aliases {
                        lines.append(
                            "complete -c \(executable) -n '__fish_seen_subcommand_from \(spec.name)' -l '\(alias.dropFirst(2))'\(valuePart)"
                        )
                    }
                }
            }
            return lines.joined(separator: "\n")
        }
    }
}
