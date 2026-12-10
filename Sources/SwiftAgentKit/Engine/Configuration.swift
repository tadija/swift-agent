import Foundation

/// Delivery is independent of the Git action and workspace mode.
public enum Delivery: String, Codable, Sendable, CaseIterable { case local, git }

public enum GitAction: String, Codable, Sendable, CaseIterable { case commit, push, pr }
public enum ExecutionMode: String, Codable, Sendable, CaseIterable { case standard, io, tasks }

public struct Configuration: Codable, Sendable, Equatable {
    public var delivery: Delivery = .local
    public var mode: ExecutionMode = .standard
    public var instructions: String = ""
    public var prompt: String?
    public var protectedPaths: [String] = []
    public var inventorySkips: [String]?
    public var baseline: [String]?
    public var verification: [String]?
    public var mission: MissionConfiguration = .init()
    public var git: GitConfiguration = .init()
    public var harness: HarnessConfiguration = .init()
    public var reviewer: ReviewerConfiguration = .init()
    public var limits: LimitsConfiguration = .init()
    public var io: IOConfiguration = .init()
    public var tasks: TasksConfiguration = .init()

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case delivery, mode, instructions, prompt, protectedPaths, inventorySkips, baseline, verification
        case mission, git, harness, reviewer, limits, io, tasks
    }

    public init(agent: AgentDefinition = .generic) {
        delivery = agent.delivery
        mode = agent.mode
        git = GitConfiguration(action: agent.gitAction, identity: agent.gitIdentity)
        mission = MissionConfiguration(completionCriteria: agent.completionCriteria)
        limits = LimitsConfiguration(saturationLimit: agent.saturationLimit)
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Configuration()
        delivery = try values.decodeIfPresent(Delivery.self, forKey: .delivery) ?? defaults.delivery
        mode = try values.decodeIfPresent(ExecutionMode.self, forKey: .mode) ?? defaults.mode
        instructions = try values.decodeIfPresent(String.self, forKey: .instructions) ?? defaults.instructions
        prompt = try values.decodeIfPresent(String.self, forKey: .prompt)
        protectedPaths = try values.decodeIfPresent([String].self, forKey: .protectedPaths) ?? defaults.protectedPaths
        inventorySkips = try values.decodeIfPresent([String].self, forKey: .inventorySkips)
        baseline = try values.decodeIfPresent([String].self, forKey: .baseline)
        verification = try values.decodeIfPresent([String].self, forKey: .verification)
        mission = values.contains(.mission) ? try values.decode(MissionConfiguration.self, forKey: .mission) : defaults.mission
        git = values.contains(.git) ? try values.decode(GitConfiguration.self, forKey: .git) : defaults.git
        harness = values.contains(.harness) ? try values.decode(HarnessConfiguration.self, forKey: .harness) : defaults.harness
        reviewer =
            values.contains(.reviewer) ? try values.decode(ReviewerConfiguration.self, forKey: .reviewer) : defaults.reviewer
        limits = values.contains(.limits) ? try values.decode(LimitsConfiguration.self, forKey: .limits) : defaults.limits
        io = values.contains(.io) ? try values.decode(IOConfiguration.self, forKey: .io) : defaults.io
        tasks = values.contains(.tasks) ? try values.decode(TasksConfiguration.self, forKey: .tasks) : defaults.tasks
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(delivery, forKey: .delivery)
        try container.encode(mode, forKey: .mode)
        try container.encode(instructions, forKey: .instructions)
        try container.encode(prompt, forKey: .prompt)
        try container.encode(protectedPaths, forKey: .protectedPaths)
        try container.encode(inventorySkips, forKey: .inventorySkips)
        try container.encode(baseline, forKey: .baseline)
        try container.encode(verification, forKey: .verification)
        try container.encode(mission, forKey: .mission)
        try container.encode(git, forKey: .git)
        try container.encode(harness, forKey: .harness)
        try container.encode(reviewer, forKey: .reviewer)
        try container.encode(limits, forKey: .limits)
        try container.encode(io, forKey: .io)
        try container.encode(tasks, forKey: .tasks)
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
            config.inventorySkips = ["target"]
        case "go":
            config.verification = ["go test ./..."]
            config.inventorySkips = ["vendor"]
        case "python":
            config.verification = ["pytest"]
            config.inventorySkips = [".venv", "venv", "__pycache__", ".pytest_cache"]
        case "node":
            config.verification = ["npm test"]
            config.inventorySkips = ["node_modules", "dist", ".next"]
        default: throw AgentError.message("Unknown preset: \(name). Choose auto, swift, rust, go, python, or node.")
        }
        return config
    }

    private static func deepMerge(_ base: [String: Any], _ override: [String: Any]) -> [String: Any] {
        var result = base
        for (key, value) in override {
            if let baseNested = result[key] as? [String: Any], let overrideNested = value as? [String: Any] {
                result[key] = deepMerge(baseNested, overrideNested)
            } else {
                result[key] = value
            }
        }
        return result
    }

    public static func load(
        workspace: Workspace, agent: AgentDefinition = .generic, userDirectory: URL? = nil
    ) throws -> Configuration {
        let urls = [
            (userDirectory ?? directory(for: agent)).appendingPathComponent("config.json"),
            workspace.root.appendingPathComponent(agent.executableName + ".json"),
        ]
        var dictionary: [String: Any] = [:]
        var sources: [String] = []
        for url in urls where FileManager.default.fileExists(atPath: url.path) {
            let values: [String: Any]
            do {
                let data = try Data(contentsOf: url)
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw AgentError.message("Expected a JSON object")
                }
                _ = try JSONDecoder().decode(Configuration.self, from: data)
                values = object
            } catch { throw AgentError.message("Cannot load configuration at \(url.path): \(error)") }
            sources.append(url.path)
            dictionary = deepMerge(dictionary, values)
        }
        let defaults =
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(Configuration(agent: agent))) as! [String: Any]
        let merged = deepMerge(defaults, dictionary)
        do {
            let configuration = try JSONDecoder().decode(
                Configuration.self, from: JSONSerialization.data(withJSONObject: merged))
            try configuration.validate()
            return configuration
        } catch { throw AgentError.message("Invalid configuration (\(sources.joined(separator: ", "))): \(error)") }
    }

    /// Settings as a run applies them. An application default branch fills an unset
    /// commit/push branch; nil remains the current branch or a generated PR topic branch.
    public func effective(agent: AgentDefinition) -> Configuration {
        var configuration = self
        if git.branch == nil, delivery == .git, git.action != .pr { configuration.git.branch = agent.gitBranch }
        return configuration
    }

    public func verificationCommands(at directory: URL) -> [String] {
        if let verification { return verification }
        if mode != .io, FileManager.default.fileExists(atPath: directory.appendingPathComponent("Package.swift").path) {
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

    public func validate(workspace: Workspace) throws {
        try validate()
        guard workspace.isGit || delivery == .local else {
            throw AgentError.message(
                "Git delivery requires a Git repository with an initial commit. Use --delivery local for an ordinary directory."
            )
        }
        guard workspace.isGit || (git.branch == nil && git.base == nil) else {
            throw AgentError.message(
                "Branch and base settings require a Git workspace; remove --branch/--base for an ordinary directory.")
        }
    }

    func validate() throws {
        try mission.validate()
        try git.validate()
        try harness.validate()
        try reviewer.validate()
        try limits.validate()
        if mode == .tasks { try tasks.validate() }
        if mode == .io { try io.validate() }
        guard inventorySkips?.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true,
            baseline?.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true,
            verification?.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true
        else { throw AgentError.message("Invalid empty command or inventory skip in repository configuration") }
    }
}
