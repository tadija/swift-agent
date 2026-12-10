import Foundation

private struct DynamicCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

func rejectUnknownConfigurationKeys<Keys: CodingKey & CaseIterable>(in decoder: Decoder, allowed: Keys.Type) throws {
    let keys = try decoder.container(keyedBy: DynamicCodingKey.self).allKeys.map(\.stringValue)
    let unknown = Set(keys).subtracting(allowed.allCases.map(\.stringValue)).sorted()
    guard unknown.isEmpty else {
        let prefix = decoder.codingPath.map(\.stringValue).joined(separator: ".")
        let qualified = prefix.isEmpty ? unknown : unknown.map { "\(prefix).\($0)" }
        throw DecodingError.dataCorrupted(
            .init(codingPath: decoder.codingPath, debugDescription: "Unknown settings: " + qualified.joined(separator: ", ")))
    }
}

private func isValidHTTPBaseURL(_ raw: String) -> Bool {
    guard let components = URLComponents(string: raw), ["http", "https"].contains(components.scheme),
        let hostname = components.host, !hostname.isEmpty, components.query == nil, components.fragment == nil,
        components.user == nil, components.password == nil
    else { return false }
    return true
}

public struct MissionConfiguration: Codable, Sendable, Equatable {
    public var name: String?
    public var completionCriteria: String?

    private enum CodingKeys: String, CodingKey, CaseIterable { case name, completionCriteria }

    public init(name: String? = nil, completionCriteria: String? = nil) {
        self.name = name
        self.completionCriteria = completionCriteria
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decodeIfPresent(String.self, forKey: .name)
        completionCriteria = try values.decodeIfPresent(String.self, forKey: .completionCriteria)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(completionCriteria, forKey: .completionCriteria)
    }

    func validate() throws {
        if let name { try Missions.validateName(name) }
        if let completionCriteria, completionCriteria.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AgentError.message("mission.completionCriteria must not be empty")
        }
    }
}

public struct GitConfiguration: Codable, Sendable, Equatable {
    public var action: GitAction = .commit
    public var branch: String?
    public var base: String?
    public var identity: String = AgentDefinition.generic.gitIdentity

    private enum CodingKeys: String, CodingKey, CaseIterable { case action, branch, base, identity }

    public init(
        action: GitAction = .commit, branch: String? = nil, base: String? = nil,
        identity: String = AgentDefinition.generic.gitIdentity
    ) {
        self.action = action
        self.branch = branch
        self.base = base
        self.identity = identity
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = GitConfiguration()
        action = try values.decodeIfPresent(GitAction.self, forKey: .action) ?? defaults.action
        branch = try values.decodeIfPresent(String.self, forKey: .branch)
        base = try values.decodeIfPresent(String.self, forKey: .base)
        identity = try values.decodeIfPresent(String.self, forKey: .identity) ?? defaults.identity
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(action, forKey: .action)
        try container.encode(branch, forKey: .branch)
        try container.encode(base, forKey: .base)
        try container.encode(identity, forKey: .identity)
    }

    func commitEnvironment() throws -> [String: String] {
        if identity == "git" { return [:] }
        let value = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identity.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
            let opening = value.lastIndex(of: "<"), value.hasSuffix(">")
        else { throw AgentError.message("Commit identity must be 'git' or 'Name <email>'") }
        let name = value[..<opening].trimmingCharacters(in: .whitespaces)
        let email = String(value[value.index(after: opening)..<value.index(before: value.endIndex)])
        guard !name.isEmpty, !email.isEmpty, !name.contains(where: { "<>".contains($0) }),
            !email.contains(where: { $0.isWhitespace || "<>".contains($0) })
        else { throw AgentError.message("Commit identity must be 'git' or 'Name <email>'") }
        return ["GIT_AUTHOR_NAME": name, "GIT_AUTHOR_EMAIL": email, "GIT_COMMITTER_NAME": name, "GIT_COMMITTER_EMAIL": email]
    }

    func validate() throws {
        _ = try commitEnvironment()
        guard branch.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.hasPrefix("-") }) ?? true,
            base.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.hasPrefix("-") }) ?? true
        else { throw AgentError.message("Branch and base must be nonempty names or revisions") }
    }
}

public struct OllamaConfiguration: Codable, Sendable, Equatable {
    public var model: String?
    public var host: String = "http://127.0.0.1:11434"
    public var maxTurns: Int = 40
    public var contextLength: Int = 32768

    private enum CodingKeys: String, CodingKey, CaseIterable { case model, host, maxTurns, contextLength }

    public init(model: String? = nil, host: String = "http://127.0.0.1:11434", maxTurns: Int = 40, contextLength: Int = 32768) {
        self.model = model
        self.host = host
        self.maxTurns = maxTurns
        self.contextLength = contextLength
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = OllamaConfiguration()
        model = try values.decodeIfPresent(String.self, forKey: .model)
        host = try values.decodeIfPresent(String.self, forKey: .host) ?? defaults.host
        maxTurns = try values.decodeIfPresent(Int.self, forKey: .maxTurns) ?? defaults.maxTurns
        contextLength = try values.decodeIfPresent(Int.self, forKey: .contextLength) ?? defaults.contextLength
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(model, forKey: .model)
        try container.encode(host, forKey: .host)
        try container.encode(maxTurns, forKey: .maxTurns)
        try container.encode(contextLength, forKey: .contextLength)
    }

    func validate() throws {
        guard isValidHTTPBaseURL(host), maxTurns > 0, maxTurns <= 200, contextLength >= 4096, contextLength <= 1_048_576,
            model.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true
        else {
            throw AgentError.message(
                "Invalid Ollama settings: use an HTTP(S) host, a nonempty model, 1–200 turns, and 4096–1048576 context tokens")
        }
    }
}

public struct OpenAIConfiguration: Codable, Sendable, Equatable {
    public var model: String?
    public var baseURL: String = "https://api.openai.com/v1"
    public var apiKeyEnv: String = "OPENAI_API_KEY"
    public var maxTurns: Int = 40
    public var contextLength: Int = 32768

    private enum CodingKeys: String, CodingKey, CaseIterable { case model, baseURL, apiKeyEnv, maxTurns, contextLength }

    public init(
        model: String? = nil, baseURL: String = "https://api.openai.com/v1", apiKeyEnv: String = "OPENAI_API_KEY",
        maxTurns: Int = 40, contextLength: Int = 32768
    ) {
        self.model = model
        self.baseURL = baseURL
        self.apiKeyEnv = apiKeyEnv
        self.maxTurns = maxTurns
        self.contextLength = contextLength
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = OpenAIConfiguration()
        model = try values.decodeIfPresent(String.self, forKey: .model)
        baseURL = try values.decodeIfPresent(String.self, forKey: .baseURL) ?? defaults.baseURL
        apiKeyEnv = try values.decodeIfPresent(String.self, forKey: .apiKeyEnv) ?? defaults.apiKeyEnv
        maxTurns = try values.decodeIfPresent(Int.self, forKey: .maxTurns) ?? defaults.maxTurns
        contextLength = try values.decodeIfPresent(Int.self, forKey: .contextLength) ?? defaults.contextLength
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(model, forKey: .model)
        try container.encode(baseURL, forKey: .baseURL)
        try container.encode(apiKeyEnv, forKey: .apiKeyEnv)
        try container.encode(maxTurns, forKey: .maxTurns)
        try container.encode(contextLength, forKey: .contextLength)
    }

    func validate() throws {
        guard isValidHTTPBaseURL(baseURL), model.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true,
            apiKeyEnv.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil, maxTurns > 0, maxTurns <= 200,
            contextLength >= 4096, contextLength <= 1_048_576
        else {
            throw AgentError.message(
                "Invalid OpenAI settings: use an HTTP(S) baseURL, a nonempty model, a valid apiKeyEnv name, 1–200 turns, and 4096–1048576 context tokens"
            )
        }
    }
}

public struct HarnessConfiguration: Codable, Sendable, Equatable {
    public var name: String?
    public var rotation: [String]?
    public var customCommand: [String]?
    public var ollama: OllamaConfiguration = .init()
    public var openai: OpenAIConfiguration = .init()

    private enum CodingKeys: String, CodingKey, CaseIterable { case name, rotation, customCommand, ollama, openai }

    public init(
        name: String? = nil, rotation: [String]? = nil, customCommand: [String]? = nil, ollama: OllamaConfiguration = .init(),
        openai: OpenAIConfiguration = .init()
    ) {
        self.name = name
        self.rotation = rotation
        self.customCommand = customCommand
        self.ollama = ollama
        self.openai = openai
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = HarnessConfiguration()
        name = try values.decodeIfPresent(String.self, forKey: .name)
        rotation = try values.decodeIfPresent([String].self, forKey: .rotation)
        customCommand = try values.decodeIfPresent([String].self, forKey: .customCommand)
        ollama = values.contains(.ollama) ? try values.decode(OllamaConfiguration.self, forKey: .ollama) : defaults.ollama
        openai = values.contains(.openai) ? try values.decode(OpenAIConfiguration.self, forKey: .openai) : defaults.openai
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(rotation, forKey: .rotation)
        try container.encode(customCommand, forKey: .customCommand)
        try container.encode(ollama, forKey: .ollama)
        try container.encode(openai, forKey: .openai)
    }

    func validate() throws {
        if let rotation, rotation.isEmpty || rotation.contains(where: { $0.isEmpty }) {
            throw AgentError.message("harness.rotation must contain at least one nonempty harness name")
        }
        guard customCommand.map({ !$0.isEmpty && !$0[0].isEmpty }) ?? true else {
            throw AgentError.message("harness.customCommand must contain a nonempty executable")
        }
        try ollama.validate()
        try openai.validate()
    }
}

public struct ReviewerConfiguration: Codable, Sendable, Equatable {
    public var harness: String?
    public var command: [String]?

    private enum CodingKeys: String, CodingKey, CaseIterable { case harness, command }

    public init(harness: String? = nil, command: [String]? = nil) {
        self.harness = harness
        self.command = command
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        harness = try values.decodeIfPresent(String.self, forKey: .harness)
        command = try values.decodeIfPresent([String].self, forKey: .command)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(harness, forKey: .harness)
        try container.encode(command, forKey: .command)
    }

    func validate() throws {
        if let harness, harness.isEmpty { throw AgentError.message("reviewer.harness must not be empty") }
    }
}

public struct LimitsConfiguration: Codable, Sendable, Equatable {
    public var maxIterations: Int = 1
    public var failureLimit: Int = 3
    public var saturationLimit: Int = AgentDefinition.generic.saturationLimit
    public var timeoutSeconds: Double = 1800
    public var maxChangedFiles: Int = 12
    public var maxPatchBytes: Int = 100_000

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case maxIterations, failureLimit, saturationLimit, timeoutSeconds, maxChangedFiles, maxPatchBytes
    }

    public init(
        maxIterations: Int = 1, failureLimit: Int = 3, saturationLimit: Int = AgentDefinition.generic.saturationLimit,
        timeoutSeconds: Double = 1800, maxChangedFiles: Int = 12, maxPatchBytes: Int = 100_000
    ) {
        self.maxIterations = maxIterations
        self.failureLimit = failureLimit
        self.saturationLimit = saturationLimit
        self.timeoutSeconds = timeoutSeconds
        self.maxChangedFiles = maxChangedFiles
        self.maxPatchBytes = maxPatchBytes
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = LimitsConfiguration()
        maxIterations = try values.decodeIfPresent(Int.self, forKey: .maxIterations) ?? defaults.maxIterations
        failureLimit = try values.decodeIfPresent(Int.self, forKey: .failureLimit) ?? defaults.failureLimit
        saturationLimit = try values.decodeIfPresent(Int.self, forKey: .saturationLimit) ?? defaults.saturationLimit
        timeoutSeconds = try values.decodeIfPresent(Double.self, forKey: .timeoutSeconds) ?? defaults.timeoutSeconds
        maxChangedFiles = try values.decodeIfPresent(Int.self, forKey: .maxChangedFiles) ?? defaults.maxChangedFiles
        maxPatchBytes = try values.decodeIfPresent(Int.self, forKey: .maxPatchBytes) ?? defaults.maxPatchBytes
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(maxIterations, forKey: .maxIterations)
        try container.encode(failureLimit, forKey: .failureLimit)
        try container.encode(saturationLimit, forKey: .saturationLimit)
        try container.encode(timeoutSeconds, forKey: .timeoutSeconds)
        try container.encode(maxChangedFiles, forKey: .maxChangedFiles)
        try container.encode(maxPatchBytes, forKey: .maxPatchBytes)
    }

    func validate() throws {
        guard maxIterations > 0, failureLimit > 0, saturationLimit > 0, timeoutSeconds.isFinite, timeoutSeconds > 0,
            timeoutSeconds <= 86400, maxChangedFiles > 0, maxChangedFiles <= 100, maxPatchBytes >= 1_000,
            maxPatchBytes <= 10_000_000
        else { throw AgentError.message("Invalid limits in repository configuration") }
    }
}

public struct IOConfiguration: Codable, Sendable, Equatable {
    public var inputPath: String = "input"
    public var outputPath: String = "output"

    private enum CodingKeys: String, CodingKey, CaseIterable { case inputPath, outputPath }

    public init(inputPath: String = "input", outputPath: String = "output") {
        self.inputPath = inputPath
        self.outputPath = outputPath
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = IOConfiguration()
        inputPath = try values.decodeIfPresent(String.self, forKey: .inputPath) ?? defaults.inputPath
        outputPath = try values.decodeIfPresent(String.self, forKey: .outputPath) ?? defaults.outputPath
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(inputPath, forKey: .inputPath)
        try container.encode(outputPath, forKey: .outputPath)
    }

    func validate() throws {
        for path in [inputPath, outputPath] { try WorkspaceFiles.validateRelativeDirectory(path) }
        let input = URL(fileURLWithPath: "/").appendingPathComponent(inputPath).standardizedFileURL.path
        let output = URL(fileURLWithPath: "/").appendingPathComponent(outputPath).standardizedFileURL.path
        guard input != output, !input.hasPrefix(output + "/"), !output.hasPrefix(input + "/") else {
            throw AgentError.message("Input and output paths must not overlap")
        }
    }
}

public struct TasksConfiguration: Codable, Sendable, Equatable {
    public var path: String = "tasks"
    public var reports: Bool = true

    private enum CodingKeys: String, CodingKey, CaseIterable { case path, reports }

    public init(path: String = "tasks", reports: Bool = true) {
        self.path = path
        self.reports = reports
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = TasksConfiguration()
        path = try values.decodeIfPresent(String.self, forKey: .path) ?? defaults.path
        reports = try values.decodeIfPresent(Bool.self, forKey: .reports) ?? defaults.reports
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(path, forKey: .path)
        try container.encode(reports, forKey: .reports)
    }

    func validate() throws { try WorkspaceFiles.validateRelativeDirectory(path) }
}
