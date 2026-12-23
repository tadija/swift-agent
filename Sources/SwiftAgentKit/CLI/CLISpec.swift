import Foundation

/// Dynamic completion source evaluated by generated shell completion scripts at tab-completion time.
enum CompletionDynamicSource: Sendable, Hashable {
    case missions
    case flows
    case directories
}

/// Single declarative specification for a CLI flag or value-taking option.
struct CLIOptionSpec: Sendable, Hashable {
    let long: String
    let short: String?
    let aliases: [String]
    let valueName: String?
    let values: [String]
    let dynamicValues: CompletionDynamicSource?
    let summary: String
    let section: String?
    let subcommand: String?
    let showInOptionsHelp: Bool

    init(
        _ long: String, short: String? = nil, aliases: [String] = [], value: String? = nil, values: [String] = [],
        dynamicValues: CompletionDynamicSource? = nil, summary: String = "", section: String? = nil, subcommand: String? = nil,
        showInOptionsHelp: Bool = true
    ) {
        self.long = long
        self.short = short
        self.aliases = aliases
        self.valueName = value
        self.values = values
        self.dynamicValues = dynamicValues
        self.summary = summary
        self.section = section
        self.subcommand = subcommand
        self.showInOptionsHelp = showInOptionsHelp
    }

    var isFlag: Bool { valueName == nil }
    var takesValue: Bool { valueName != nil }
    var isWorkspaceOption: Bool { long == "--workspace" }

    /// All accepted spellings for this option (`short`, `long`, and `aliases`).
    var spellings: [String] {
        var result: [String] = []
        if let short { result.append(short) }
        result.append(long)
        result.append(contentsOf: aliases)
        return result
    }

    /// Help-column label such as `-C, --workspace DIR` or `--tasks`.
    var helpLabel: String {
        let names = short.map { "\($0), \(long)" } ?? long
        return valueName.map { "\(names) \($0)" } ?? names
    }

    /// Inline synopsis token such as `[--count N]` or `--at HH:MM`.
    func synopsisToken(optional: Bool = true) -> String {
        let core = valueName.map { "\(long) \($0)" } ?? long
        return optional ? "[\(core)]" : core
    }

    static let workspace = CLIOptionSpec(
        "--workspace", short: "-C", value: "DIR", dynamicValues: .directories,
        summary: "Target workspace directory (default: current directory)")

    static func format(values: [String] = ["text", "json"], summary: String = "text (default) or json") -> CLIOptionSpec {
        CLIOptionSpec("--format", value: "FORMAT", values: values, summary: summary)
    }

    static let trustWorkspace = CLIOptionSpec(
        "--trust-workspace", summary: "Acknowledge sensitive overrides in workspace config and silence trust warnings")

    static let noWorkspaceConfig = CLIOptionSpec(
        "--no-workspace-config", summary: "Ignore repository-local {name}.json (use user config, defaults, and CLI flags only)")
}

/// Single declarative command, subcommand, option, help, and completion catalog.
struct CLICommandSpec: Sendable {
    struct SubcommandHelp: Sendable {
        let synopsis: String
        let summary: String
    }

    let name: String
    let summary: String
    let subcommands: [String]
    let dynamicArguments: CompletionDynamicSource?
    let optionSpecs: [CLIOptionSpec]
    let acceptsWorkspace: Bool
    let requiresSourceUpdate: Bool
    let usageLines: [String]
    let descriptionLines: [String]
    let subcommandsHeading: String?
    let subcommandHelps: [SubcommandHelp]
    let footerLines: [String]

    init(
        name: String, summary: String, subcommands: [String] = [], dynamicArguments: CompletionDynamicSource? = nil,
        optionSpecs: [CLIOptionSpec] = [], acceptsWorkspace: Bool = true, requiresSourceUpdate: Bool = false,
        usageLines: [String] = [], descriptionLines: [String] = [], subcommandsHeading: String? = nil,
        subcommandHelps: [SubcommandHelp] = [], footerLines: [String] = []
    ) {
        self.name = name
        self.summary = summary
        self.subcommands = subcommands
        self.dynamicArguments = dynamicArguments
        if acceptsWorkspace && !optionSpecs.contains(where: \.isWorkspaceOption) {
            self.optionSpecs = [.workspace] + optionSpecs
        } else {
            self.optionSpecs = optionSpecs
        }
        self.acceptsWorkspace = acceptsWorkspace
        self.requiresSourceUpdate = requiresSourceUpdate
        self.usageLines = usageLines
        self.descriptionLines = descriptionLines
        self.subcommandsHeading = subcommandsHeading
        self.subcommandHelps = subcommandHelps
        self.footerLines = footerLines
    }

    /// All accepted option spellings (including short flags like `-C`/`-m` and aliases like `--base`).
    var options: [String] { optionSpecs.flatMap(\.spellings) }

    /// Completion value hints keyed by every accepted spelling of options with static choices.
    var optionValues: [String: [String]] {
        var result: [String: [String]] = [:]
        for option in optionSpecs where !option.values.isEmpty {
            for spelling in option.spellings { result[spelling] = option.values }
        }
        return result
    }

    func flagNames(subcommand: String? = nil) -> Set<String> {
        Set(optionSpecs.filter { $0.isFlag && (subcommand == nil || $0.subcommand == subcommand) }.flatMap(\.spellings))
    }

    func valueOptionNames(subcommand: String? = nil, includeWorkspace: Bool = false) -> Set<String> {
        Set(
            optionSpecs.filter {
                $0.takesValue && (includeWorkspace || !$0.isWorkspaceOption)
                    && (subcommand == nil || $0.subcommand == subcommand)
            }.flatMap(\.spellings))
    }

    func canonicalName(for spelling: String, subcommand: String? = nil) -> String? {
        optionSpecs.first { (subcommand == nil || $0.subcommand == subcommand) && $0.spellings.contains(spelling) }?.long
    }

    func synopsis(forSubcommand subcommand: String, required: Set<String> = []) -> String {
        optionSpecs.filter { $0.subcommand == subcommand }.map { $0.synopsisToken(optional: !required.contains($0.long)) }
            .joined(separator: " ")
    }

    func renderHelp(agent: AgentDefinition, sourceUpdateEnabled: Bool) -> String {
        let defaults = Configuration(agent: agent)
        func interpolate(_ text: String) -> String {
            text.replacingOccurrences(of: "{name}", with: agent.executableName).replacingOccurrences(
                of: "{delivery}", with: defaults.workspace.delivery.rawValue
            ).replacingOccurrences(of: "{action}", with: defaults.git.action.rawValue).replacingOccurrences(
                of: "{mode}", with: agent.mode.rawValue
            ).replacingOccurrences(
                of: "{updateStatus}",
                with: sourceUpdateEnabled
                    ? "Update this executable from its configured source repository."
                    : "Source self-update is not enabled for this executable.")
        }

        var blocks: [String] = []
        if !usageLines.isEmpty {
            let rendered = usageLines.enumerated().map { index, line in (index == 0 ? "Usage: " : "       ") + interpolate(line)
            }
            blocks.append(rendered.joined(separator: "\n"))
        }
        if !descriptionLines.isEmpty { blocks.append(descriptionLines.map(interpolate).joined(separator: "\n")) }
        if let heading = subcommandsHeading, !subcommandHelps.isEmpty {
            var lines = [heading]
            for item in subcommandHelps {
                let synopsis = interpolate(item.synopsis)
                let desc = interpolate(item.summary)
                if synopsis.count > 32 {
                    lines.append("  \(synopsis)")
                    lines.append("  \(String(repeating: " ", count: 34))\(desc)")
                } else {
                    lines.append("  \(synopsis.padding(toLength: 34, withPad: " ", startingAt: 0))\(desc)")
                }
            }
            blocks.append(lines.joined(separator: "\n"))
        }

        let visibleOptions = optionSpecs.filter(\.showInOptionsHelp)
        if !visibleOptions.isEmpty {
            var sectionOrder: [String] = []
            var grouped: [String: [CLIOptionSpec]] = [:]
            for option in visibleOptions {
                let title = option.section ?? "Options"
                if grouped[title] == nil { sectionOrder.append(title) }
                grouped[title, default: []].append(option)
            }
            for title in sectionOrder {
                var lines = ["\(title):"]
                for option in grouped[title] ?? [] {
                    let label = option.helpLabel
                    let padded = label.count < 34 ? label.padding(toLength: 34, withPad: " ", startingAt: 0) : label + "  "
                    lines.append("  \(padded)\(interpolate(option.summary))")
                }
                blocks.append(lines.joined(separator: "\n"))
            }
        }
        if !footerLines.isEmpty { blocks.append(footerLines.map(interpolate).joined(separator: "\n")) }
        return blocks.joined(separator: "\n\n")
    }

    static let harnessChoices = [
        "codex", "claude", "pi", "opencode", "agy", "copilot", "ollama", "openai", "anthropic", "gemini",
    ]
    static let presetChoices = ["auto", "swift", "rust", "go", "python", "node"]
    static let scheduleDayChoices = ["daily", "weekdays", "weekends", "mon-fri"]

    private static var runOptionSpecs: [CLIOptionSpec] {
        let missions = Missions.all.map(\.name)
        let flows = Flows.bundled.map(\.name)
        let deliveries = Delivery.allCases.map(\.rawValue)
        let actions = GitAction.allCases.map(\.rawValue)
        let forges = GitForge.allCases.map(\.rawValue)
        let modes = ExecutionMode.allCases.map(\.rawValue)
        let sandboxes = SandboxMode.allCases.map(\.rawValue)
        return [
            CLIOptionSpec(
                "--mission", value: "NAME|PATH", values: missions, dynamicValues: .missions,
                summary: "Select a workspace, user, or bundled mission, or a Markdown file", section: "Work & iterations"),
            CLIOptionSpec(
                "--tasks", summary: "Work through queued Markdown tasks in tasks/ (combinable with --mission)",
                section: "Work & iterations"),
            CLIOptionSpec(
                "--instructions", value: "TEXT", summary: "Override configured project guidance", section: "Work & iterations"),
            CLIOptionSpec(
                "--count", value: "N", summary: "Maximum iterations (default: 1; overrides flow stage limit with --flow)",
                section: "Work & iterations"),
            CLIOptionSpec("--duration", value: "DURATION", summary: "Execution window, e.g. 4h", section: "Work & iterations"),
            CLIOptionSpec("--until", value: "HH:MM", summary: "Local stop time (24-hour HH:MM)", section: "Work & iterations"),
            CLIOptionSpec(
                "--completion", value: "TEXT", summary: "Define completion criteria for this run", section: "Work & iterations"),
            CLIOptionSpec(
                "--flow", value: "NAME|PATH", values: flows, dynamicValues: .flows,
                summary: "Run a multi-stage flow by name or JSON path (see '{name} flow list')", section: "Flows"),
            CLIOptionSpec(
                "--stage", value: "NAME", summary: "Start a flow at this stage, skipping earlier stages", section: "Flows"),
            CLIOptionSpec("--resume", summary: "Resume an interrupted or stopped flow from its checkpoint", section: "Flows"),
            CLIOptionSpec(
                "--harness", value: "NAMES", values: harnessChoices,
                summary: "Built-in, provider, or tool name (comma-separated to rotate; see '{name} harness')",
                section: "Harness & review"),
            CLIOptionSpec(
                "--reviewer", value: "NAME", values: harnessChoices,
                summary: "Independently evaluate verified results (optional)", section: "Harness & review"),
            CLIOptionSpec(
                "--ollama-model", value: "NAME", summary: "Installed Ollama model with tool support",
                section: "Harness & review"),
            CLIOptionSpec(
                "--ollama-host", value: "URL", summary: "Ollama server URL (default: http://127.0.0.1:11434)",
                section: "Harness & review"),
            CLIOptionSpec(
                "--openai-model", value: "NAME", summary: "OpenAI-compatible chat model", section: "Harness & review"),
            CLIOptionSpec(
                "--openai-host", value: "URL", summary: "OpenAI-compatible base URL (default: https://api.openai.com/v1)",
                section: "Harness & review"),
            CLIOptionSpec(
                "--openai-key-env", value: "NAME", summary: "Environment variable holding API key (default: OPENAI_API_KEY)",
                section: "Harness & review"),
            CLIOptionSpec(
                "--anthropic-model", value: "NAME", summary: "Anthropic Messages API model", section: "Harness & review"),
            CLIOptionSpec(
                "--anthropic-host", value: "URL", summary: "Anthropic API base URL (default: https://api.anthropic.com/v1)",
                section: "Harness & review"),
            CLIOptionSpec(
                "--anthropic-key-env", value: "NAME",
                summary: "Environment variable holding API key (default: ANTHROPIC_API_KEY)", section: "Harness & review"),
            CLIOptionSpec("--gemini-model", value: "NAME", summary: "Google Gemini API model", section: "Harness & review"),
            CLIOptionSpec(
                "--gemini-host", value: "URL",
                summary: "Gemini API base URL (default: https://generativelanguage.googleapis.com/v1beta)",
                section: "Harness & review"),
            CLIOptionSpec(
                "--gemini-key-env", value: "NAME", summary: "Environment variable holding API key (default: GEMINI_API_KEY)",
                section: "Harness & review"),
            CLIOptionSpec("--yolo", summary: "Enable permissive harness permissions", section: "Harness & review"),
            CLIOptionSpec(
                "--delivery", value: "DELIVERY", values: deliveries, summary: "local or git (default: {delivery})",
                section: "Delivery & Git"),
            CLIOptionSpec(
                "--action", value: "ACTION", values: actions, summary: "commit, push, pr, or squash (default: {action})",
                section: "Delivery & Git"),
            CLIOptionSpec(
                "--forge", value: "FORGE", values: forges,
                summary: "auto (default), github (gh), or gitlab (glab) for PR delivery", section: "Delivery & Git"),
            CLIOptionSpec(
                "--branch", value: "NAME", summary: "Working branch or topic branch (PR/squash)", section: "Delivery & Git"),
            CLIOptionSpec(
                "--base", value: "REV", summary: "Starting revision for a new branch, or base branch (PR/squash)",
                section: "Delivery & Git"),
            CLIOptionSpec("--force", summary: "Adopt an existing target branch from its tip", section: "Delivery & Git"),
            CLIOptionSpec(
                "--identity", value: "VALUE", summary: "\"Name <email>\" or git for configured Git identity",
                section: "Delivery & Git"),
            CLIOptionSpec(
                "--workspace", short: "-C", value: "DIR", dynamicValues: .directories,
                summary: "Target workspace directory (default: current directory)", section: "Workspace & execution"),
            CLIOptionSpec(
                "--mode", value: "MODE", values: modes, summary: "Workspace shape: standard or io (default: {mode})",
                section: "Workspace & execution"),
            CLIOptionSpec(
                "--sandbox", value: "MODE", values: sandboxes,
                summary: "off (default), workspace, strict, or container sandbox", section: "Workspace & execution"),
            CLIOptionSpec(
                "--trust-workspace", summary: "Acknowledge sensitive overrides in workspace config and silence trust warnings",
                section: "Workspace & execution"),
            CLIOptionSpec(
                "--no-workspace-config",
                summary: "Ignore repository-local {name}.json (use user config, defaults, and CLI flags only)",
                section: "Workspace & execution"),
            CLIOptionSpec(
                "--skip-checks", summary: "Skip both baseline and verification commands", section: "Workspace & execution"),
            CLIOptionSpec(
                "--verbose", summary: "Print full commit messages or local summaries per iteration",
                section: "Workspace & execution"),
            CLIOptionSpec(
                "--stream", summary: "Stream live harness and model output to stderr", section: "Workspace & execution"),
            CLIOptionSpec(
                "--format", value: "FORMAT", values: ["text", "jsonl"], summary: "text (default) or jsonl lifecycle events",
                section: "Workspace & execution"),
        ]
    }

    private static var scheduleOptionSpecs: [CLIOptionSpec] {
        let missions = Missions.all.map(\.name)
        let flows = Flows.bundled.map(\.name)
        let modes = ExecutionMode.allCases.map(\.rawValue)
        let deliveries = Delivery.allCases.map(\.rawValue)
        let actions = GitAction.allCases.map(\.rawValue)
        let forges = GitForge.allCases.map(\.rawValue)
        let sandboxes = SandboxMode.allCases.map(\.rawValue)
        return [
            CLIOptionSpec("--at", value: "HH:MM", subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--duration", value: "DURATION", subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--days", value: "DAYS", values: scheduleDayChoices, subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec(
                "--mission", value: "NAME|PATH", values: missions, dynamicValues: .missions, subcommand: "add",
                showInOptionsHelp: false), CLIOptionSpec("--tasks", subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec(
                "--flow", value: "NAME|PATH", values: flows, dynamicValues: .flows, subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--count", value: "N", subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--mode", value: "MODE", values: modes, subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--delivery", value: "DELIVERY", values: deliveries, subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--action", value: "ACTION", values: actions, subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--forge", value: "FORGE", values: forges, subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--branch", value: "NAME", subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--base", value: "REV", subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--harness", value: "NAME", values: harnessChoices, subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--reviewer", value: "NAME", values: harnessChoices, subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--sandbox", value: "MODE", values: sandboxes, subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--instructions", value: "TEXT", subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--yolo", subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--skip-checks", subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--env-file", value: "PATH", subcommand: "add", showInOptionsHelp: false),
            CLIOptionSpec("--tail", value: "N", subcommand: "logs", showInOptionsHelp: false),
            CLIOptionSpec("--format", value: "FORMAT", values: ["text", "json"], subcommand: "list", showInOptionsHelp: false),
        ]
    }

    static func catalog(scaffoldingEnabled: Bool = true) -> [CLICommandSpec] {
        let scheduleOptions = scheduleOptionSpecs
        let scheduleAddSynopsis =
            "add "
            + scheduleOptions.filter { $0.subcommand == "add" }.map {
                $0.synopsisToken(optional: !["--at", "--duration"].contains($0.long))
            }.joined(separator: " ")

        let initOptions: [CLIOptionSpec] =
            [
                CLIOptionSpec(
                    "--preset", value: "NAME", values: presetChoices,
                    summary: "Pre-configure verification/skips (auto, swift, rust, go, python, node)")
            ]
            + (scaffoldingEnabled
                ? [
                    CLIOptionSpec(
                        "--name", value: "NAME", summary: "Product display name (scaffolding)", subcommand: "scaffold"),
                    CLIOptionSpec(
                        "--directory", value: "PATH", summary: "Output package directory (scaffolding)", subcommand: "scaffold"),
                    CLIOptionSpec(
                        "--repository", value: "URL", summary: "Source repository URL for updates (scaffolding)",
                        subcommand: "scaffold"),
                ] : [])

        return [
            CLICommandSpec(
                name: "run", summary: "Run a mission in the current workspace", optionSpecs: runOptionSpecs,
                usageLines: ["{name} run [options]"], descriptionLines: ["Run a mission in the current workspace."],
                footerLines: [
                    "Defaults:", "  CLI options override workspace and user configuration.",
                    "  Harness: auto-detect. Checks: swift test for Swift packages; configure verification or [] to skip.",
                    "  State: $XDG_DATA_HOME/{name} (default ~/.local/share/{name}).",
                ]),
            CLICommandSpec(
                name: "flow", summary: "List flows, inspect flow checkpoint status, or print JSON",
                subcommands: ["list", "status"], dynamicArguments: .flows,
                optionSpecs: [.format(summary: "text (default) or json (for 'flow list' and 'flow status')")],
                usageLines: [
                    "{name} flow list [--format text|json]", "{name} flow status [--format text|json]", "{name} flow NAME",
                ],
                descriptionLines: [
                    "List discovered multi-stage flows with origins, inspect the latest flow checkpoint, or print a flow's JSON definition.",
                    "Run a flow with '{name} run --flow NAME [options]' (or '--flow PATH'), and resume an interrupted flow with '--resume'.",
                ]),
            CLICommandSpec(
                name: "squash", summary: "Squash a topic branch onto its base branch",
                optionSpecs: [
                    CLIOptionSpec("--branch", value: "NAME", summary: "Source topic branch to squash (required)"),
                    CLIOptionSpec(
                        "--into", aliases: ["--base"], value: "NAME",
                        summary: "Target base branch (alias: --base; defaults to current branch)"),
                    CLIOptionSpec(
                        "--message", short: "-m", value: "TEXT", summary: "Explicit commit message (skips AI generation)"),
                    CLIOptionSpec("--identity", value: "VALUE", summary: "\"Name <email>\" or git for configured Git identity"),
                    CLIOptionSpec(
                        "--harness", value: "NAME", values: harnessChoices,
                        summary: "Harness to generate the commit message from the final diff (deterministic if omitted)"),
                    CLIOptionSpec("--delete-branch", summary: "Delete the source branch after squashing (if not checked out)"),
                    .trustWorkspace, .noWorkspaceConfig, .format(),
                ], usageLines: ["{name} squash --branch NAME [options]"],
                descriptionLines: [
                    "Atomically squash-merge a topic branch onto a base branch with a structured commit message."
                ]),
            CLICommandSpec(
                name: "status", summary: "Show the latest session and active phase", optionSpecs: [.format()],
                usageLines: ["{name} status [--format text|json]"],
                descriptionLines: ["Show the latest recorded session and active phase for the current workspace."]),
            CLICommandSpec(
                name: "history", summary: "List or prune recorded workspace iterations",
                optionSpecs: [
                    CLIOptionSpec("--limit", value: "N", summary: "Show only the newest N recorded iterations"),
                    CLIOptionSpec("--prune", value: "N", summary: "Delete older records beyond the newest N"), .format(),
                ], usageLines: ["{name} history [--limit N | --prune N] [--format text|json]"],
                descriptionLines: ["List or prune recorded workspace iterations."]),
            CLICommandSpec(
                name: "logs", summary: "Print saved transcript or check output for an iteration",
                optionSpecs: [
                    CLIOptionSpec("--tail", value: "N", summary: "Show only the last N lines"),
                    CLIOptionSpec(
                        "--checks", summary: "Show baseline and verification check outputs instead of the transcript"),
                ], usageLines: ["{name} logs [ITERATION_ID] [--tail N] [--checks]"],
                descriptionLines: [
                    "Print the saved harness transcript or recorded check output for an iteration.",
                    "Defaults to the latest iteration; accepts a full or prefix iteration ID.",
                ]),
            CLICommandSpec(
                name: "stop", summary: "Request cancellation of the active session",
                usageLines: ["{name} stop [-C DIR | --workspace DIR]"],
                descriptionLines: ["Request cancellation of the active session in the target workspace."]),
            CLICommandSpec(
                name: "config", summary: "Print effective configuration or next prompt",
                optionSpecs: [CLIOptionSpec("--prompt", summary: "Print the full prompt with instructions and recent history")],
                usageLines: ["{name} config [--prompt]"],
                descriptionLines: ["Print effective runtime configuration, or the full prompt sent to the next iteration."]),
            CLICommandSpec(
                name: "doctor", summary: "Check workspace, mission, harness, and checks",
                optionSpecs: [
                    CLIOptionSpec("--check", summary: "Run baseline and verification checks in the workspace"), .trustWorkspace,
                    .noWorkspaceConfig, .format(),
                ], usageLines: ["{name} doctor [--check] [--trust-workspace | --no-workspace-config] [--format text|json]"],
                descriptionLines: [
                    "Check workspace, mission, harness, and verification configuration.",
                    "Reports workspace, harness, and check readiness even when no mission is configured.",
                ]),
            CLICommandSpec(
                name: "mission", summary: "List discovered missions or print Markdown", subcommands: ["list"],
                dynamicArguments: .missions, optionSpecs: [.format(summary: "text (default) or json (for 'mission list')")],
                usageLines: ["{name} mission list [--format text|json]", "{name} mission NAME"],
                descriptionLines: ["List discovered missions with origins, or print a mission's Markdown."]),
            CLICommandSpec(
                name: "task", summary: "Manage the workspace task queue", subcommands: ["list", "add", "retry", "skip"],
                optionSpecs: [
                    CLIOptionSpec("--body", value: "TEXT", subcommand: "add", showInOptionsHelp: false),
                    CLIOptionSpec(
                        "--format", value: "FORMAT", values: ["text", "json"], subcommand: "list", showInOptionsHelp: false),
                ], usageLines: ["{name} task <list|add|retry|skip> [options]"],
                descriptionLines: ["Manage the workspace task queue."], subcommandsHeading: "Task subcommands:",
                subcommandHelps: [
                    SubcommandHelp(
                        synopsis: "list [--format text|json]", summary: "List pending, active, done, and skipped tasks"),
                    SubcommandHelp(
                        synopsis: "add TITLE [--body TEXT]", summary: "Create the next numbered Markdown task in tasks/"),
                    SubcommandHelp(synopsis: "retry", summary: "Move the active wip/ task back to pending"),
                    SubcommandHelp(synopsis: "skip", summary: "Move the active wip/ task to skipped/"),
                ]),
            CLICommandSpec(
                name: "harness", summary: "List built-in harness availability", optionSpecs: [.format()],
                usageLines: ["{name} harness [--format text|json]"],
                descriptionLines: ["List built-in harness and configured custom tool availability in the current workspace."]),
            CLICommandSpec(
                name: "schedule", summary: "Manage schedules and launchd/systemd timers",
                subcommands: ["add", "list", "status", "logs", "install", "uninstall", "remove"], optionSpecs: scheduleOptions,
                usageLines: ["{name} schedule <add|list|status|logs|install|uninstall|remove> [options]"],
                descriptionLines: ["Manage generated schedule files and native launchd/systemd timers."],
                subcommandsHeading: "Schedule subcommands:",
                subcommandHelps: [
                    SubcommandHelp(
                        synopsis: scheduleAddSynopsis,
                        summary: "Generate a schedule (host local time; days: daily, weekdays, weekends, mon-fri, mon,wed,fri)"),
                    SubcommandHelp(synopsis: "list [--format text|json]", summary: "List generated schedules"),
                    SubcommandHelp(
                        synopsis: "status [ID] [--format text|json]", summary: "Show installation status and log info"),
                    SubcommandHelp(synopsis: "logs ID [--tail N]", summary: "Print captured schedule log output"),
                    SubcommandHelp(synopsis: "install ID", summary: "Install and activate the native launchd/systemd timer"),
                    SubcommandHelp(synopsis: "uninstall ID", summary: "Deactivate and unload the native launchd/systemd timer"),
                    SubcommandHelp(synopsis: "remove ID", summary: "Unload any active native timer and remove schedule files"),
                ]),
            CLICommandSpec(
                name: "clean", summary: "Remove abandoned worktrees and staging artifacts",
                optionSpecs: [
                    CLIOptionSpec("--dry-run", summary: "Report removable worktrees and artifacts without deleting them"),
                    .format(),
                ], usageLines: ["{name} clean [--dry-run] [--format text|json]"],
                descriptionLines: [
                    "Remove abandoned disposable worktrees and temporary staging artifacts for the current workspace."
                ]),
            CLICommandSpec(
                name: "completion", summary: "Print zsh, bash, or fish completion script",
                subcommands: ShellCompletion.Shell.allCases.map(\.rawValue), acceptsWorkspace: false,
                usageLines: ["{name} completion <zsh|bash|fish>"],
                descriptionLines: ["Print a shell completion script for {name}."]),
            CLICommandSpec(
                name: "init",
                summary: scaffoldingEnabled
                    ? "Create runtime config (--preset), or scaffold an agent package (init NAME)"
                    : "Create runtime configuration (--preset)", optionSpecs: initOptions,
                usageLines: scaffoldingEnabled
                    ? [
                        "{name} init IDENTIFIER [--name NAME] [--directory PATH] [--repository URL]",
                        "{name} init [--preset auto|swift|rust|go|python|node]",
                    ] : ["{name} init [--preset NAME]"],
                descriptionLines: scaffoldingEnabled
                    ? [
                        "Generate a specialized agent package without network access, or create runtime configuration ({name}.json).",
                        "IDENTIFIER: lowercase ASCII letter followed by letters, digits, or hyphens.",
                        "Defaults: title-cased identifier, ./IDENTIFIER, source updates disabled.",
                    ] : ["Create runtime workspace configuration ({name}.json)."]),
            CLICommandSpec(
                name: "update", summary: "Update this executable from configured source", acceptsWorkspace: false,
                requiresSourceUpdate: true, usageLines: ["{name} update"], descriptionLines: ["{updateStatus}"]),
        ]
    }

    static var catalog: [CLICommandSpec] { catalog(scaffoldingEnabled: true) }

    static func named(_ name: String, scaffoldingEnabled: Bool = true) -> CLICommandSpec? {
        catalog(scaffoldingEnabled: scaffoldingEnabled).first { $0.name == name }
    }

    static func specs(sourceUpdateEnabled: Bool, scaffoldingEnabled: Bool = true) -> [CLICommandSpec] {
        catalog(scaffoldingEnabled: scaffoldingEnabled).filter { !$0.requiresSourceUpdate || sourceUpdateEnabled }
    }

    static var workspaceCommands: Set<String> { Set(catalog.filter(\.acceptsWorkspace).map(\.name)) }

    static func valueOptions(for command: String) -> Set<String> { named(command)?.valueOptionNames() ?? [] }
}
