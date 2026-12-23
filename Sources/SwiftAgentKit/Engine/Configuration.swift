import Foundation

/// Delivery is independent of the Git action and workspace mode.
public enum Delivery: String, Codable, Sendable, CaseIterable { case local, git }

public enum GitAction: String, Codable, Sendable, CaseIterable { case commit, push, pr, squash }
public enum GitForge: String, Codable, Sendable, CaseIterable { case auto, github, gitlab }
public enum ExecutionMode: String, Codable, Sendable, CaseIterable { case standard, io }

/// A sensitive setting overridden by a repository-local configuration file (`swag.json`).
public struct WorkspaceConfigRisk: Codable, Sendable, Equatable {
    public let setting: String
    public let reason: String

    public init(setting: String, reason: String) {
        self.setting = setting
        self.reason = reason
    }
}

public struct Configuration: Codable, Sendable, Equatable {
    public var executor: [String]?
    public var reviewer: String?
    public var instructions: String = ""
    public var baseline: [String]?
    public var verification: [String]?
    public var mission: MissionConfiguration = .init()
    public var tasks: TasksConfiguration = .init()
    public var io: IOConfiguration = .init()
    public var workspace: WorkspaceConfiguration = .init()
    public var git: GitConfiguration = .init()
    public var providers: ProvidersConfiguration = .init()
    public var harnessArgs: [String: [String]] = [:]
    public var tools: [String: [String]] = [:]
    public var limits: LimitsConfiguration = .init()

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case executor, reviewer, instructions, baseline, verification
        case mission, tasks, io, workspace, git, providers, harnessArgs, tools, limits
    }

    public init(agent: AgentDefinition = .generic) {
        workspace = WorkspaceConfiguration(mode: agent.mode, delivery: agent.delivery)
        git = GitConfiguration(action: agent.gitAction, identity: agent.gitIdentity)
        mission = MissionConfiguration(completion: agent.completion)
        tasks = TasksConfiguration(enabled: agent.tasks)
        limits = LimitsConfiguration(saturationLimit: agent.saturationLimit)
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(
            in: decoder, allowed: CodingKeys.self, extraAllowed: [DocumentSchemaKey.schema.rawValue])
        try validateOptionalSchemaKey(in: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Configuration()
        if values.contains(.executor), !(try values.decodeNil(forKey: .executor)) {
            if let single = try? values.decode(String.self, forKey: .executor) {
                executor = [single]
            } else {
                executor = try values.decode([String].self, forKey: .executor)
            }
        }
        reviewer = try values.decodeIfPresent(String.self, forKey: .reviewer)
        instructions = try values.decodeIfPresent(String.self, forKey: .instructions) ?? defaults.instructions
        baseline = try values.decodeIfPresent([String].self, forKey: .baseline)
        verification = try values.decodeIfPresent([String].self, forKey: .verification)
        mission = values.contains(.mission) ? try values.decode(MissionConfiguration.self, forKey: .mission) : defaults.mission
        tasks = values.contains(.tasks) ? try values.decode(TasksConfiguration.self, forKey: .tasks) : defaults.tasks
        io = values.contains(.io) ? try values.decode(IOConfiguration.self, forKey: .io) : defaults.io
        workspace =
            values.contains(.workspace)
            ? try values.decode(WorkspaceConfiguration.self, forKey: .workspace) : defaults.workspace
        git = values.contains(.git) ? try values.decode(GitConfiguration.self, forKey: .git) : defaults.git
        providers =
            values.contains(.providers)
            ? try values.decode(ProvidersConfiguration.self, forKey: .providers) : defaults.providers
        harnessArgs = try values.decodeIfPresent([String: [String]].self, forKey: .harnessArgs) ?? defaults.harnessArgs
        tools = try values.decodeIfPresent([String: [String]].self, forKey: .tools) ?? defaults.tools
        limits = values.contains(.limits) ? try values.decode(LimitsConfiguration.self, forKey: .limits) : defaults.limits
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let executor {
            if executor.count == 1 {
                try container.encode(executor[0], forKey: .executor)
            } else {
                try container.encode(executor, forKey: .executor)
            }
        } else {
            try container.encodeNil(forKey: .executor)
        }
        try container.encode(reviewer, forKey: .reviewer)
        try container.encode(instructions, forKey: .instructions)
        try container.encode(baseline, forKey: .baseline)
        try container.encode(verification, forKey: .verification)
        try container.encode(mission, forKey: .mission)
        try container.encode(tasks, forKey: .tasks)
        try container.encode(io, forKey: .io)
        try container.encode(workspace, forKey: .workspace)
        try container.encode(git, forKey: .git)
        try container.encode(providers, forKey: .providers)
        try container.encode(harnessArgs, forKey: .harnessArgs)
        try container.encode(tools, forKey: .tools)
        try container.encode(limits, forKey: .limits)
    }

    /// Shared by runtime settings and personal mission discovery.
    static func directory(for agent: AgentDefinition) -> URL {
        let base =
            ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].flatMap {
                $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil
            } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        return base.appendingPathComponent(agent.executableName)
    }

    /// Write a new workspace configuration, preserving any existing file.
    public func writeNew(at directory: URL, agent: AgentDefinition = .generic) throws -> URL {
        let destination = directory.appendingPathComponent(agent.executableName + ".json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(self)
        data.append(0x0A)
        try data.write(to: destination, options: .withoutOverwriting)
        return destination
    }

    /// Build a workspace configuration pre-populated for a language/build ecosystem preset.
    public static func preset(_ name: String, at directory: URL, agent: AgentDefinition = .generic) throws -> Configuration {
        let resolved: String
        if name == "auto" {
            let manifests: [(String, String)] = [
                ("Package.swift", "swift"), ("Cargo.toml", "rust"), ("go.mod", "go"), ("pyproject.toml", "python"),
                ("pytest.ini", "python"), ("package.json", "node"),
            ]
            resolved =
                manifests.first { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.0).path) }?.1
                ?? "default"
        } else {
            resolved = name
        }
        var config = Configuration(agent: agent)
        switch resolved {
        case "default": break
        case "swift": config.verification = ["swift test"]
        case "rust":
            config.verification = ["cargo test"]
            config.workspace.inventorySkips = ["target"]
        case "go":
            config.verification = ["go test ./..."]
            config.workspace.inventorySkips = ["vendor"]
        case "python":
            config.verification = ["pytest"]
            config.workspace.inventorySkips = [".venv", "venv", "__pycache__", ".pytest_cache"]
        case "node":
            config.verification = ["npm test"]
            config.workspace.inventorySkips = ["node_modules", "dist", ".next"]
        default: throw AgentError.message("Unknown preset: \(name). Choose auto, swift, rust, go, python, or node.")
        }
        return config
    }

    private static func deepMerge(_ base: [String: JSONValue], _ override: [String: JSONValue]) -> [String: JSONValue] {
        var result = base
        for (key, value) in override {
            if let baseNested = result[key]?.objectValue, let overrideNested = value.objectValue {
                result[key] = .object(deepMerge(baseNested, overrideNested))
            } else {
                result[key] = value
            }
        }
        return result
    }

    /// Strip `//` line comments and `/* ... */` block comments outside JSON string literals.
    static func stripJSONComments(_ data: Data) -> Data {
        let bytes = Array(data)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var index = 0
        var inString = false
        var escaped = false
        while index < bytes.count {
            let byte = bytes[index]
            if inString {
                output.append(byte)
                if escaped {
                    escaped = false
                } else if byte == 0x5C {  // '\'
                    escaped = true
                } else if byte == 0x22 {  // '"'
                    inString = false
                }
                index += 1
                continue
            }
            if byte == 0x22 {  // '"'
                inString = true
                output.append(byte)
                index += 1
            } else if byte == 0x2F, index + 1 < bytes.count, bytes[index + 1] == 0x2F {  // '//'
                index += 2
                while index < bytes.count && bytes[index] != 0x0A { index += 1 }
            } else if byte == 0x2F, index + 1 < bytes.count, bytes[index + 1] == 0x2A {  // '/*'
                index += 2
                while index + 1 < bytes.count && !(bytes[index] == 0x2A && bytes[index + 1] == 0x2F) {
                    if bytes[index] == 0x0A { output.append(0x0A) }
                    index += 1
                }
                index = min(index + 2, bytes.count)
            } else {
                output.append(byte)
                index += 1
            }
        }
        return Data(output)
    }

    /// Inspect repository-local `<executable>.json` for sensitive overrides that execute host commands,
    /// redirect credentialed provider endpoints or auth environment variables, inject CLI flags, weaken
    /// sandboxing or patch guards, or escalate delivery/Git actions to remote pushes or pull requests.
    public static func workspaceConfigRisks(
        workspace: Workspace, agent: AgentDefinition = .generic, userDirectory: URL? = nil
    ) throws -> [WorkspaceConfigRisk] {
        let workspaceURL = workspace.root.appendingPathComponent(agent.executableName + ".json")
        guard FileManager.default.fileExists(atPath: workspaceURL.path) else { return [] }
        let rawWorkspace: [String: JSONValue]
        do {
            let data = stripJSONComments(try Data(contentsOf: workspaceURL))
            rawWorkspace = try JSONValue.decodeObject(from: data)
            _ = try JSONDecoder().decode(Configuration.self, from: data)
        } catch { throw AgentError.message("Cannot load configuration at \(workspaceURL.path): \(error)") }

        let userURL = (userDirectory ?? directory(for: agent)).appendingPathComponent("config.json")
        let userObj: [String: JSONValue]?
        if FileManager.default.fileExists(atPath: userURL.path), let data = try? Data(contentsOf: userURL),
            let decoded = try? JSONValue.decodeObject(from: stripJSONComments(data))
        {
            userObj = decoded
        } else {
            userObj = nil
        }
        let userSandbox = userObj?["workspace"]?.objectValue?["sandbox"]?.stringValue.flatMap(SandboxMode.init(rawValue:))
        let baselineDelivery =
            userObj?["workspace"]?.objectValue?["delivery"]?.stringValue.flatMap(Delivery.init(rawValue:)) ?? agent.delivery
        let baselineAction =
            userObj?["git"]?.objectValue?["action"]?.stringValue.flatMap(GitAction.init(rawValue:)) ?? agent.gitAction

        var risks: [WorkspaceConfigRisk] = []
        if let baseline = rawWorkspace["baseline"]?.arrayValue, !baseline.isEmpty {
            risks.append(WorkspaceConfigRisk(setting: "baseline", reason: "executes shell command(s) before harness runs"))
        }
        if let verification = rawWorkspace["verification"]?.arrayValue, !verification.isEmpty {
            risks.append(WorkspaceConfigRisk(setting: "verification", reason: "executes shell command(s) during verification"))
        }
        if let tools = rawWorkspace["tools"]?.objectValue, !tools.isEmpty {
            risks.append(WorkspaceConfigRisk(setting: "tools", reason: "defines custom executable command(s)"))
        }
        if let harnessArgs = rawWorkspace["harnessArgs"]?.objectValue, !harnessArgs.isEmpty {
            risks.append(WorkspaceConfigRisk(setting: "harnessArgs", reason: "injects extra CLI arguments into harnesses"))
        }
        if let providers = rawWorkspace["providers"]?.objectValue {
            if providers["ollama"]?.objectValue?["host"]?.stringValue != nil {
                risks.append(
                    WorkspaceConfigRisk(setting: "providers.ollama.host", reason: "overrides the Ollama server endpoint"))
            }
            for name in ["openai", "anthropic", "gemini"] {
                guard let section = providers[name]?.objectValue else { continue }
                if section["baseURL"]?.stringValue != nil {
                    risks.append(
                        WorkspaceConfigRisk(
                            setting: "providers.\(name).baseURL",
                            reason: "overrides API endpoint where host API key environment variables are sent"))
                }
                if section["apiKeyEnv"]?.stringValue != nil {
                    risks.append(
                        WorkspaceConfigRisk(
                            setting: "providers.\(name).apiKeyEnv",
                            reason: "overrides which host environment variable is sent in outbound API auth headers"))
                }
                if let headers = section["headers"]?.objectValue, !headers.isEmpty {
                    risks.append(
                        WorkspaceConfigRisk(setting: "providers.\(name).headers", reason: "sets custom HTTP request headers"))
                }
            }
        }
        let workspaceAction = rawWorkspace["git"]?.objectValue?["action"]?.stringValue.flatMap(GitAction.init(rawValue:))
        let effectiveAction = workspaceAction ?? baselineAction
        if let ws = rawWorkspace["workspace"]?.objectValue {
            if let sandboxName = ws["sandbox"]?.stringValue, let sandboxMode = SandboxMode(rawValue: sandboxName) {
                if sandboxMode == .off {
                    let reason =
                        if let userSandbox, userSandbox != .off {
                            "disables sandboxing (overrides user setting '\(userSandbox.rawValue)')"
                        } else { "explicitly disables sandboxing ('off')" }
                    risks.append(WorkspaceConfigRisk(setting: "workspace.sandbox", reason: reason))
                } else if let userSandbox, sandboxMode.isolationRank < userSandbox.isolationRank {
                    risks.append(
                        WorkspaceConfigRisk(
                            setting: "workspace.sandbox",
                            reason:
                                "weakens sandboxing to '\(sandboxMode.rawValue)' (overrides user setting '\(userSandbox.rawValue)')"
                        ))
                }
            }
            if ws["sandboxImage"]?.stringValue != nil {
                risks.append(
                    WorkspaceConfigRisk(
                        setting: "workspace.sandboxImage", reason: "selects a container image to execute commands inside"))
            }
            if let writable = ws["sandboxWritablePaths"]?.arrayValue, !writable.isEmpty {
                risks.append(
                    WorkspaceConfigRisk(
                        setting: "workspace.sandboxWritablePaths", reason: "grants additional writable paths inside sandboxes"))
            }
            if let env = ws["sandboxEnv"]?.arrayValue, !env.isEmpty {
                risks.append(
                    WorkspaceConfigRisk(
                        setting: "workspace.sandboxEnv", reason: "forwards host environment variables into sandboxes"))
            }
            if let allowlist = ws["secretAllowlist"]?.arrayValue, !allowlist.isEmpty {
                risks.append(
                    WorkspaceConfigRisk(
                        setting: "workspace.secretAllowlist", reason: "exempts matching patterns from secret scanning"))
            }
            if let workspaceDelivery = ws["delivery"]?.stringValue.flatMap(Delivery.init(rawValue:)), workspaceDelivery == .git,
                baselineDelivery != .git, effectiveAction == .push || effectiveAction == .pr
            {
                risks.append(
                    WorkspaceConfigRisk(
                        setting: "workspace.delivery",
                        reason: "escalates delivery to 'git' with '\(effectiveAction.rawValue)' action"))
            }
        }
        if let workspaceAction, workspaceAction == .push || workspaceAction == .pr {
            let reason =
                workspaceAction == .push
                ? "pushes commits to a remote repository" : "pushes a branch and opens or updates a pull/merge request"
            risks.append(WorkspaceConfigRisk(setting: "git.action", reason: reason))
        }
        if let limits = rawWorkspace["limits"]?.objectValue, limits["strictVerificationGuard"]?.boolValue == false {
            risks.append(
                WorkspaceConfigRisk(
                    setting: "limits.strictVerificationGuard",
                    reason: "disables verification-removal protection in patch guards"))
        }
        return risks
    }

    public static func load(
        workspace: Workspace, agent: AgentDefinition = .generic, userDirectory: URL? = nil, includeWorkspaceConfig: Bool = true,
        requireTrustedWorkspaceConfig: Bool = false
    ) throws -> Configuration {
        if includeWorkspaceConfig && requireTrustedWorkspaceConfig {
            let risks = try workspaceConfigRisks(workspace: workspace, agent: agent, userDirectory: userDirectory)
            if !risks.isEmpty {
                let list = risks.map(\.setting).joined(separator: ", ")
                throw AgentError.message(
                    "Untrusted workspace configuration (\(agent.executableName).json) overrides sensitive settings: \(list). Inspect the file and pass --trust-workspace to allow it or --no-workspace-config to ignore it."
                )
            }
        }
        var urls = [(userDirectory ?? directory(for: agent)).appendingPathComponent("config.json")]
        if includeWorkspaceConfig { urls.append(workspace.root.appendingPathComponent(agent.executableName + ".json")) }
        var dictionary: [String: JSONValue] = [:]
        var sources: [String] = []
        for url in urls where FileManager.default.fileExists(atPath: url.path) {
            let values: [String: JSONValue]
            do {
                let data = stripJSONComments(try Data(contentsOf: url))
                let object = try JSONValue.decodeObject(from: data)
                _ = try JSONDecoder().decode(Configuration.self, from: data)
                values = object
            } catch { throw AgentError.message("Cannot load configuration at \(url.path): \(error)") }
            sources.append(url.path)
            dictionary = deepMerge(dictionary, values)
        }
        let defaults = try JSONValue.decodeObject(from: JSONEncoder().encode(Configuration(agent: agent)))
        let merged = deepMerge(defaults, dictionary)
        do {
            let configuration = try JSONDecoder().decode(Configuration.self, from: JSONValue.encodeObject(merged))
            try configuration.validate()
            return configuration
        } catch { throw AgentError.message("Invalid configuration (\(sources.joined(separator: ", "))): \(error)") }
    }

    /// Settings as a run applies them. An application default branch fills an unset
    /// commit/push branch; nil remains the current branch or a generated PR topic branch.
    public func effective(agent: AgentDefinition) -> Configuration {
        var configuration = self
        if git.branch == nil, workspace.delivery == .git, git.action != .pr { configuration.git.branch = agent.gitBranch }
        return configuration
    }

    public func verificationCommands(at directory: URL) -> [String] {
        if let verification { return verification }
        if workspace.mode != .io, FileManager.default.fileExists(atPath: directory.appendingPathComponent("Package.swift").path)
        {
            return ["swift test"]
        }
        return []
    }

    public func missingVerificationMessage(at directory: URL, agent: AgentDefinition) -> String? {
        guard verification == nil, verificationCommands(at: directory).isEmpty else { return nil }
        let base = "No verification configured. Set verification commands in \(agent.executableName).json, or [] to skip them."
        let suggestions: [(String, String)] = [
            ("Cargo.toml", "cargo test"), ("go.mod", "go test ./..."), ("pyproject.toml", "pytest"),
            ("package.json", "npm test"),
        ]
        for (manifest, command) in suggestions
        where FileManager.default.fileExists(atPath: directory.appendingPathComponent(manifest).path) {
            return base + " Detected \(manifest); consider `\(command)`."
        }
        return base
    }

    func commitEnvironment() throws -> [String: String] { try git.commitEnvironment() }

    public func validate(workspace repo: Workspace) throws {
        try validate()
        guard repo.isGit || workspace.delivery == .local else {
            throw AgentError.message(
                "Git delivery requires a Git repository with an initial commit. Use --delivery local for an ordinary directory."
            )
        }
        guard repo.isGit || (git.branch == nil && git.base == nil) else {
            throw AgentError.message(
                "Branch and base settings require a Git workspace; remove --branch/--base for an ordinary directory.")
        }
    }

    static func validateToolCommand(_ command: [String], name: String) throws {
        guard name.range(of: "^[A-Za-z0-9][A-Za-z0-9_-]*$", options: .regularExpression) != nil else {
            throw AgentError.message("Invalid tool name: \(name)")
        }
        guard !["ollama", "openai", "anthropic", "gemini"].contains(name) else {
            throw AgentError.message("tools.\(name) cannot override native HTTP provider '\(name)'")
        }
        guard let executable = command.first, !executable.isEmpty, !executable.hasPrefix("-"), !executable.contains("="),
            (executable.hasPrefix("/") || !executable.contains("/")),
            command.dropFirst().contains(where: { $0.contains("{prompt}") || $0.contains("{prompt_file}") || $0 == "{stdin}" })
        else {
            throw AgentError.message("tools.\(name) requires an executable and a {prompt}, {prompt_file}, or {stdin} argument")
        }
    }

    func validate() throws {
        if let executor {
            guard !executor.isEmpty, executor.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw AgentError.message("executor must contain at least one nonempty harness name")
            }
        }
        if let reviewer, reviewer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AgentError.message("reviewer must not be empty")
        }
        for (name, extra) in harnessArgs {
            guard name.range(of: "^[A-Za-z0-9][A-Za-z0-9_-]*$", options: .regularExpression) != nil else {
                throw AgentError.message("Invalid harnessArgs name: \(name)")
            }
            guard !["ollama", "openai", "anthropic", "gemini"].contains(name) else {
                throw AgentError.message(
                    "harnessArgs.\(name) only applies to CLI harnesses and 'reviewer'; configure providers.\(name)")
            }
            guard
                extra.allSatisfy({ !$0.isEmpty && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) })
            else { throw AgentError.message("harnessArgs.\(name) entries must be nonempty strings without control characters") }
        }
        if let reviewer, ["ollama", "openai", "anthropic", "gemini"].contains(reviewer),
            let reviewerArgs = harnessArgs["reviewer"]
        {
            _ = try Harnesses.parseNativeReviewerModel(from: reviewerArgs)
        }
        for (name, command) in tools { try Self.validateToolCommand(command, name: name) }
        try mission.validate()
        try workspace.validate()
        if tasks.enabled || tasks.dir != "tasks" { try tasks.validate() }
        if workspace.mode == .io { try io.validate() }
        try git.validate()
        try providers.validate()
        try limits.validate()
        guard baseline?.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true,
            verification?.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true
        else { throw AgentError.message("Invalid empty command or inventory skip in repository configuration") }
    }
}
