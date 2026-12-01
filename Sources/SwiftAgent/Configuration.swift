import Foundation

/// Delivery is independent of the Git action and workspace layout.
public enum DeliveryMode: String, Codable, Sendable, CaseIterable {
    case local, git
}

public enum GitAction: String, Codable, Sendable, CaseIterable { case commit, push, pr }
public enum WorkspaceLayout: String, Codable, Sendable, CaseIterable { case standard, io, tasks }

public struct Configuration: Codable {
    public var gitAction: GitAction = .commit
    public var layout: WorkspaceLayout = .standard
    public var tasksPath: String = "tasks"
    public var reviewerHarness: String?
    public var reviewerCommand: [String]?
    public var inputPath: String = "input"
    public var outputPath: String = "output"
    public var mode: DeliveryMode = .local
    public var commitIdentity: String = AgentDefinition.generic.commitIdentity
    public var missionName: String?
    public var completionCriteria: String?
    public var harnesses: [String]?
    public var harness: String?
    public var ollamaModel: String?
    public var ollamaHost: String = "http://127.0.0.1:11434"
    public var ollamaMaxTurns: Int = 40
    public var ollamaContextLength: Int = 32768
    public var customCommand: [String]?
    public var protectedPaths: [String] = []
    public var instructions: String = ""
    public var prompt: String?
    public var maxIterations: Int = 1
    public var failureLimit: Int = 3
    public var saturationLimit: Int = AgentDefinition.generic.consecutiveNoCandidateLimit
    public var branch: String?
    public var base: String?
    public var baseline: [String]?
    public var verification: [String]?
    public var timeoutSeconds: Double = 1800
    public var maxChangedFiles: Int = 12
    private enum CodingKeys: String, CodingKey, CaseIterable {
        case gitAction, layout, inputPath, outputPath, tasksPath, reviewerHarness, reviewerCommand
        case missionName, completionCriteria, harnesses
        case mode, commitIdentity, harness, customCommand, protectedPaths, instructions, prompt
        case ollamaModel, ollamaHost, ollamaMaxTurns, ollamaContextLength
        case maxIterations, failureLimit, saturationLimit, branch, base, baseline, verification
        case timeoutSeconds, maxChangedFiles
    }

    public init(agent: AgentDefinition = .generic) {
        completionCriteria = agent.completionCriteria
        mode = agent.defaultMode
        gitAction = agent.defaultGitAction
        layout = agent.defaultLayout
        commitIdentity = agent.commitIdentity
        saturationLimit = agent.consecutiveNoCandidateLimit
    }

    private struct SettingKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    public init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: SettingKey.self).allKeys.map(\.stringValue)
        let unknown = Set(keys).subtracting(CodingKeys.allCases.map(\.rawValue)).sorted()
        guard unknown.isEmpty else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "Unknown settings: " + unknown.joined(separator: ", ")))
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Configuration()
        gitAction = try values.decodeIfPresent(GitAction.self, forKey: .gitAction) ?? defaults.gitAction
        layout = try values.decodeIfPresent(WorkspaceLayout.self, forKey: .layout) ?? defaults.layout
        tasksPath = try values.decodeIfPresent(String.self, forKey: .tasksPath) ?? defaults.tasksPath
        reviewerHarness = try values.decodeIfPresent(String.self, forKey: .reviewerHarness)
        reviewerCommand = try values.decodeIfPresent([String].self, forKey: .reviewerCommand)
        inputPath = try values.decodeIfPresent(String.self, forKey: .inputPath) ?? defaults.inputPath
        outputPath = try values.decodeIfPresent(String.self, forKey: .outputPath) ?? defaults.outputPath
        mode = try values.decodeIfPresent(DeliveryMode.self, forKey: .mode) ?? defaults.mode
        commitIdentity = try values.decodeIfPresent(String.self, forKey: .commitIdentity) ?? defaults.commitIdentity
        missionName = try values.decodeIfPresent(String.self, forKey: .missionName)
        completionCriteria = try values.decodeIfPresent(String.self, forKey: .completionCriteria)
        harnesses = try values.decodeIfPresent([String].self, forKey: .harnesses)
        harness = try values.decodeIfPresent(String.self, forKey: .harness)
        ollamaModel = try values.decodeIfPresent(String.self, forKey: .ollamaModel)
        ollamaHost = try values.decodeIfPresent(String.self, forKey: .ollamaHost) ?? defaults.ollamaHost
        ollamaMaxTurns = try values.decodeIfPresent(Int.self, forKey: .ollamaMaxTurns) ?? defaults.ollamaMaxTurns
        ollamaContextLength = try values.decodeIfPresent(Int.self, forKey: .ollamaContextLength) ?? defaults.ollamaContextLength
        customCommand = try values.decodeIfPresent([String].self, forKey: .customCommand)
        protectedPaths = try values.decodeIfPresent([String].self, forKey: .protectedPaths) ?? defaults.protectedPaths
        instructions = try values.decodeIfPresent(String.self, forKey: .instructions) ?? defaults.instructions
        prompt = try values.decodeIfPresent(String.self, forKey: .prompt)
        maxIterations = try values.decodeIfPresent(Int.self, forKey: .maxIterations) ?? defaults.maxIterations
        failureLimit = try values.decodeIfPresent(Int.self, forKey: .failureLimit) ?? defaults.failureLimit
        saturationLimit = try values.decodeIfPresent(Int.self, forKey: .saturationLimit) ?? defaults.saturationLimit
        branch = try values.decodeIfPresent(String.self, forKey: .branch)
        base = try values.decodeIfPresent(String.self, forKey: .base)
        baseline = try values.decodeIfPresent([String].self, forKey: .baseline)
        verification = try values.decodeIfPresent([String].self, forKey: .verification)
        timeoutSeconds = try values.decodeIfPresent(Double.self, forKey: .timeoutSeconds) ?? defaults.timeoutSeconds
        maxChangedFiles = try values.decodeIfPresent(Int.self, forKey: .maxChangedFiles) ?? defaults.maxChangedFiles
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(commitIdentity, forKey: .commitIdentity)
        try container.encode(mode, forKey: .mode)
        try container.encode(gitAction, forKey: .gitAction)
        try container.encode(layout, forKey: .layout)
        try container.encode(tasksPath, forKey: .tasksPath)
        try container.encode(reviewerHarness, forKey: .reviewerHarness)
        try container.encode(reviewerCommand, forKey: .reviewerCommand)
        try container.encode(inputPath, forKey: .inputPath)
        try container.encode(outputPath, forKey: .outputPath)
        try container.encode(missionName, forKey: .missionName)
        try container.encode(completionCriteria, forKey: .completionCriteria)
        try container.encode(harnesses, forKey: .harnesses)
        try container.encode(harness, forKey: .harness)
        try container.encode(ollamaModel, forKey: .ollamaModel)
        try container.encode(ollamaHost, forKey: .ollamaHost)
        try container.encode(ollamaMaxTurns, forKey: .ollamaMaxTurns)
        try container.encode(ollamaContextLength, forKey: .ollamaContextLength)
        try container.encode(customCommand, forKey: .customCommand)
        try container.encode(protectedPaths, forKey: .protectedPaths)
        try container.encode(instructions, forKey: .instructions)
        try container.encode(prompt, forKey: .prompt)
        try container.encode(maxIterations, forKey: .maxIterations)
        try container.encode(failureLimit, forKey: .failureLimit)
        try container.encode(saturationLimit, forKey: .saturationLimit)
        try container.encode(branch, forKey: .branch)
        try container.encode(base, forKey: .base)
        try container.encode(baseline, forKey: .baseline)
        try container.encode(verification, forKey: .verification)
        try container.encode(timeoutSeconds, forKey: .timeoutSeconds)
        try container.encode(maxChangedFiles, forKey: .maxChangedFiles)
    }

    /// Shared by runtime settings and personal mission discovery.
    static func directory(for agent: AgentDefinition) -> URL {
        let base = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
            .flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        return base.appendingPathComponent(agent.stateNamespace)
    }

    public static func load(workspace: Workspace, agent: AgentDefinition = .generic) throws -> Configuration {
        let urls = [directory(for: agent).appendingPathComponent("config.json"), workspace.root.appendingPathComponent(agent.executableName + ".json")]
        var dictionary: [String: Any] = [:]
        let supportedKeys = Set(CodingKeys.allCases.map(\.rawValue))
        var sources: [String] = []
        for url in urls where FileManager.default.fileExists(atPath: url.path) {
            let values: [String: Any]
            do {
                guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
                    throw AgentError.message("Expected a JSON object")
                }
                let unknown = Set(object.keys).subtracting(supportedKeys).sorted()
                guard unknown.isEmpty else {
                    throw AgentError.message("Unknown settings: " + unknown.joined(separator: ", "))
                }
                values = object
            } catch {
                throw AgentError.message("Cannot load configuration at \(url.path): \(error)")
            }
            sources.append(url.path)
            dictionary.merge(values) { _, new in new }
        }
        let defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Configuration(agent: agent))) as! [String: Any]
        let merged = defaults.merging(dictionary) { _, new in new }
        do {
            let configuration = try JSONDecoder().decode(Configuration.self, from: JSONSerialization.data(withJSONObject: merged))
            try configuration.validate()
            return configuration
        } catch {
            throw AgentError.message("Invalid configuration (\(sources.joined(separator: ", "))): \(error)")
        }
    }

    /// Settings as a run applies them. An application default branch fills an unset
    /// commit/push branch; nil remains the current branch or a generated PR topic branch.
    public func effective(agent: AgentDefinition) -> Configuration {
        var configuration = self
        if branch == nil, mode == .git, gitAction != .pr { configuration.branch = agent.defaultBranch }
        return configuration
    }

    func commitEnvironment() throws -> [String: String] {
        if commitIdentity == "git" { return [:] }
        let value = commitIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !commitIdentity.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let opening = value.lastIndex(of: "<"), value.hasSuffix(">") else {
            throw AgentError.message("Commit identity must be 'git' or 'Name <email>'")
        }
        let name = value[..<opening].trimmingCharacters(in: .whitespaces)
        let email = String(value[value.index(after: opening)..<value.index(before: value.endIndex)])
        guard !name.isEmpty, !email.isEmpty,
              !name.contains(where: { "<>".contains($0) }),
              !email.contains(where: { $0.isWhitespace || "<>".contains($0) }) else {
            throw AgentError.message("Commit identity must be 'git' or 'Name <email>'")
        }
        return ["GIT_AUTHOR_NAME": name, "GIT_AUTHOR_EMAIL": email,
                "GIT_COMMITTER_NAME": name, "GIT_COMMITTER_EMAIL": email]
    }

    public func validate(workspace: Workspace) throws {
        try validate()
        guard workspace.isGit || mode == .local else {
            throw AgentError.message("Git delivery requires a Git repository with an initial commit. Use --mode local for an ordinary directory.")
        }
        guard workspace.isGit || (branch == nil && base == nil) else {
            throw AgentError.message("Branch and base settings require a Git workspace; remove --branch/--base for an ordinary directory.")
        }
    }

    func validate() throws {
        _ = try commitEnvironment()
        if let missionName { try Missions.validateName(missionName) }
        if let harnesses, harnesses.isEmpty || harnesses.contains(where: { $0.isEmpty }) {
            throw AgentError.message("harnesses must contain at least one nonempty harness name")
        }
        if let completionCriteria, completionCriteria.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AgentError.message("completionCriteria must not be empty")
        }
        if layout == .tasks { try TaskQueue.validateRelativePath(tasksPath) }
        if let reviewerHarness, reviewerHarness.isEmpty { throw AgentError.message("reviewerHarness must not be empty") }
        if layout == .io {
            for path in [inputPath, outputPath] {
                guard !path.isEmpty, !path.contains("\0"), !path.hasPrefix("/"), !path.split(separator: "/").contains(where: { $0 == ".." || $0.lowercased() == ".git" }), path != "." else {
                    throw AgentError.message("IO paths must be relative workspace directories without .. or .git")
                }
            }
            let input = URL(fileURLWithPath: "/").appendingPathComponent(inputPath).standardizedFileURL.path
            let output = URL(fileURLWithPath: "/").appendingPathComponent(outputPath).standardizedFileURL.path
            guard input != output, !input.hasPrefix(output + "/"), !output.hasPrefix(input + "/") else {
                throw AgentError.message("Input and output paths must not overlap")
            }
        }
        guard branch.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.hasPrefix("-") }) ?? true,
              base.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.hasPrefix("-") }) ?? true else {
            throw AgentError.message("Branch and base must be nonempty names or revisions")
        }
        guard let host = URLComponents(string: ollamaHost), ["http", "https"].contains(host.scheme),
              let hostname = host.host, !hostname.isEmpty, host.query == nil, host.fragment == nil,
              host.user == nil, host.password == nil,
              ollamaMaxTurns > 0, ollamaMaxTurns <= 200,
              ollamaContextLength >= 4096, ollamaContextLength <= 1_048_576,
              ollamaModel.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true else {
            throw AgentError.message("Invalid Ollama settings: use an HTTP(S) ollamaHost, a nonempty model, 1–200 turns, and 4096–1048576 context tokens")
        }
        guard maxIterations > 0, failureLimit > 0, saturationLimit > 0,
              customCommand.map({ !$0.isEmpty && !$0[0].isEmpty }) ?? true,
              timeoutSeconds.isFinite, timeoutSeconds > 0, timeoutSeconds <= 86400,
              maxChangedFiles > 0, maxChangedFiles <= 100,
              baseline?.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true,
              verification?.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true else {
            throw AgentError.message("Invalid limits or empty verification command in repository configuration")
        }
    }
}
