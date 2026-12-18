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
    public var prompt: String?
    public var completionCriteria: String?

    private enum CodingKeys: String, CodingKey, CaseIterable { case name, prompt, completionCriteria }

    public init(name: String? = nil, prompt: String? = nil, completionCriteria: String? = nil) {
        self.name = name
        self.prompt = prompt
        self.completionCriteria = completionCriteria
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decodeIfPresent(String.self, forKey: .name)
        prompt = try values.decodeIfPresent(String.self, forKey: .prompt)
        completionCriteria = try values.decodeIfPresent(String.self, forKey: .completionCriteria)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(prompt, forKey: .prompt)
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
    public var forge: GitForge = .auto
    public var branch: String?
    public var base: String?
    public var identity: String = AgentDefinition.generic.gitIdentity
    public var includeHarness: Bool = true

    private enum CodingKeys: String, CodingKey, CaseIterable { case action, forge, branch, base, identity, includeHarness }

    public init(
        action: GitAction = .commit, forge: GitForge = .auto, branch: String? = nil, base: String? = nil,
        identity: String = AgentDefinition.generic.gitIdentity, includeHarness: Bool = true
    ) {
        self.action = action
        self.forge = forge
        self.branch = branch
        self.base = base
        self.identity = identity
        self.includeHarness = includeHarness
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = GitConfiguration()
        action = try values.decodeIfPresent(GitAction.self, forKey: .action) ?? defaults.action
        forge = try values.decodeIfPresent(GitForge.self, forKey: .forge) ?? defaults.forge
        branch = try values.decodeIfPresent(String.self, forKey: .branch)
        base = try values.decodeIfPresent(String.self, forKey: .base)
        identity = try values.decodeIfPresent(String.self, forKey: .identity) ?? defaults.identity
        includeHarness = try values.decodeIfPresent(Bool.self, forKey: .includeHarness) ?? defaults.includeHarness
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(action, forKey: .action)
        try container.encode(forge, forKey: .forge)
        try container.encode(branch, forKey: .branch)
        try container.encode(base, forKey: .base)
        try container.encode(identity, forKey: .identity)
        try container.encode(includeHarness, forKey: .includeHarness)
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
    public var temperature: Double?

    private enum CodingKeys: String, CodingKey, CaseIterable { case model, host, maxTurns, contextLength, temperature }

    public init(
        model: String? = nil, host: String = "http://127.0.0.1:11434", maxTurns: Int = 40, contextLength: Int = 32768,
        temperature: Double? = nil
    ) {
        self.model = model
        self.host = host
        self.maxTurns = maxTurns
        self.contextLength = contextLength
        self.temperature = temperature
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = OllamaConfiguration()
        model = try values.decodeIfPresent(String.self, forKey: .model)
        host = try values.decodeIfPresent(String.self, forKey: .host) ?? defaults.host
        maxTurns = try values.decodeIfPresent(Int.self, forKey: .maxTurns) ?? defaults.maxTurns
        contextLength = try values.decodeIfPresent(Int.self, forKey: .contextLength) ?? defaults.contextLength
        temperature = try values.decodeIfPresent(Double.self, forKey: .temperature)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(model, forKey: .model)
        try container.encode(host, forKey: .host)
        try container.encode(maxTurns, forKey: .maxTurns)
        try container.encode(contextLength, forKey: .contextLength)
        try container.encode(temperature, forKey: .temperature)
    }

    func validate() throws {
        guard isValidHTTPBaseURL(host), maxTurns > 0, maxTurns <= 200, contextLength >= 4096, contextLength <= 1_048_576,
            model.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true,
            temperature.map({ $0.isFinite && $0 >= 0 && $0 <= 2 }) ?? true
        else {
            throw AgentError.message(
                "Invalid Ollama settings: use an HTTP(S) host, a nonempty model, 1–200 turns, 4096–1048576 context tokens, and temperature 0–2"
            )
        }
    }
}

private func isValidHTTPHeaderMap(_ headers: [String: String]) -> Bool {
    headers.allSatisfy { name, value in
        name.range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) != nil && !value.isEmpty
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

public struct OpenAIConfiguration: Codable, Sendable, Equatable {
    public var model: String?
    public var baseURL: String = "https://api.openai.com/v1"
    public var apiKeyEnv: String = "OPENAI_API_KEY"
    public var maxTurns: Int = 40
    public var contextLength: Int = 32768
    public var temperature: Double?
    public var headers: [String: String] = [:]

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case model, baseURL, apiKeyEnv, maxTurns, contextLength, temperature, headers
    }

    public init(
        model: String? = nil, baseURL: String = "https://api.openai.com/v1", apiKeyEnv: String = "OPENAI_API_KEY",
        maxTurns: Int = 40, contextLength: Int = 32768, temperature: Double? = nil, headers: [String: String] = [:]
    ) {
        self.model = model
        self.baseURL = baseURL
        self.apiKeyEnv = apiKeyEnv
        self.maxTurns = maxTurns
        self.contextLength = contextLength
        self.temperature = temperature
        self.headers = headers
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
        temperature = try values.decodeIfPresent(Double.self, forKey: .temperature)
        headers = try values.decodeIfPresent([String: String].self, forKey: .headers) ?? defaults.headers
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(model, forKey: .model)
        try container.encode(baseURL, forKey: .baseURL)
        try container.encode(apiKeyEnv, forKey: .apiKeyEnv)
        try container.encode(maxTurns, forKey: .maxTurns)
        try container.encode(contextLength, forKey: .contextLength)
        try container.encode(temperature, forKey: .temperature)
        try container.encode(headers, forKey: .headers)
    }

    func validate() throws {
        guard isValidHTTPBaseURL(baseURL), model.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true,
            apiKeyEnv.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil, maxTurns > 0, maxTurns <= 200,
            contextLength >= 4096, contextLength <= 1_048_576, temperature.map({ $0.isFinite && $0 >= 0 && $0 <= 2 }) ?? true,
            isValidHTTPHeaderMap(headers)
        else {
            throw AgentError.message(
                "Invalid OpenAI settings: use an HTTP(S) baseURL, a nonempty model, a valid apiKeyEnv name, 1–200 turns, 4096–1048576 context tokens, temperature 0–2, and valid headers"
            )
        }
    }
}

public struct AnthropicConfiguration: Codable, Sendable, Equatable {
    public var model: String?
    public var baseURL: String = "https://api.anthropic.com/v1"
    public var apiKeyEnv: String = "ANTHROPIC_API_KEY"
    public var maxTurns: Int = 40
    public var contextLength: Int = 65536
    public var temperature: Double?
    public var headers: [String: String] = [:]

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case model, baseURL, apiKeyEnv, maxTurns, contextLength, temperature, headers
    }

    public init(
        model: String? = nil, baseURL: String = "https://api.anthropic.com/v1", apiKeyEnv: String = "ANTHROPIC_API_KEY",
        maxTurns: Int = 40, contextLength: Int = 65536, temperature: Double? = nil, headers: [String: String] = [:]
    ) {
        self.model = model
        self.baseURL = baseURL
        self.apiKeyEnv = apiKeyEnv
        self.maxTurns = maxTurns
        self.contextLength = contextLength
        self.temperature = temperature
        self.headers = headers
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AnthropicConfiguration()
        model = try values.decodeIfPresent(String.self, forKey: .model)
        baseURL = try values.decodeIfPresent(String.self, forKey: .baseURL) ?? defaults.baseURL
        apiKeyEnv = try values.decodeIfPresent(String.self, forKey: .apiKeyEnv) ?? defaults.apiKeyEnv
        maxTurns = try values.decodeIfPresent(Int.self, forKey: .maxTurns) ?? defaults.maxTurns
        contextLength = try values.decodeIfPresent(Int.self, forKey: .contextLength) ?? defaults.contextLength
        temperature = try values.decodeIfPresent(Double.self, forKey: .temperature)
        headers = try values.decodeIfPresent([String: String].self, forKey: .headers) ?? defaults.headers
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(model, forKey: .model)
        try container.encode(baseURL, forKey: .baseURL)
        try container.encode(apiKeyEnv, forKey: .apiKeyEnv)
        try container.encode(maxTurns, forKey: .maxTurns)
        try container.encode(contextLength, forKey: .contextLength)
        try container.encode(temperature, forKey: .temperature)
        try container.encode(headers, forKey: .headers)
    }

    func validate() throws {
        guard isValidHTTPBaseURL(baseURL), model.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true,
            apiKeyEnv.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil, maxTurns > 0, maxTurns <= 200,
            contextLength >= 4096, contextLength <= 1_048_576, temperature.map({ $0.isFinite && $0 >= 0 && $0 <= 1 }) ?? true,
            isValidHTTPHeaderMap(headers)
        else {
            throw AgentError.message(
                "Invalid Anthropic settings: use an HTTP(S) baseURL, a nonempty model, a valid apiKeyEnv name, 1–200 turns, 4096–1048576 context tokens, temperature 0–1, and valid headers"
            )
        }
    }
}

public struct GeminiConfiguration: Codable, Sendable, Equatable {
    public var model: String?
    public var baseURL: String = "https://generativelanguage.googleapis.com/v1beta"
    public var apiKeyEnv: String = "GEMINI_API_KEY"
    public var maxTurns: Int = 40
    public var contextLength: Int = 65536
    public var temperature: Double?
    public var headers: [String: String] = [:]

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case model, baseURL, apiKeyEnv, maxTurns, contextLength, temperature, headers
    }

    public init(
        model: String? = nil, baseURL: String = "https://generativelanguage.googleapis.com/v1beta",
        apiKeyEnv: String = "GEMINI_API_KEY", maxTurns: Int = 40, contextLength: Int = 65536, temperature: Double? = nil,
        headers: [String: String] = [:]
    ) {
        self.model = model
        self.baseURL = baseURL
        self.apiKeyEnv = apiKeyEnv
        self.maxTurns = maxTurns
        self.contextLength = contextLength
        self.temperature = temperature
        self.headers = headers
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = GeminiConfiguration()
        model = try values.decodeIfPresent(String.self, forKey: .model)
        baseURL = try values.decodeIfPresent(String.self, forKey: .baseURL) ?? defaults.baseURL
        apiKeyEnv = try values.decodeIfPresent(String.self, forKey: .apiKeyEnv) ?? defaults.apiKeyEnv
        maxTurns = try values.decodeIfPresent(Int.self, forKey: .maxTurns) ?? defaults.maxTurns
        contextLength = try values.decodeIfPresent(Int.self, forKey: .contextLength) ?? defaults.contextLength
        temperature = try values.decodeIfPresent(Double.self, forKey: .temperature)
        headers = try values.decodeIfPresent([String: String].self, forKey: .headers) ?? defaults.headers
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(model, forKey: .model)
        try container.encode(baseURL, forKey: .baseURL)
        try container.encode(apiKeyEnv, forKey: .apiKeyEnv)
        try container.encode(maxTurns, forKey: .maxTurns)
        try container.encode(contextLength, forKey: .contextLength)
        try container.encode(temperature, forKey: .temperature)
        try container.encode(headers, forKey: .headers)
    }

    func validate() throws {
        guard isValidHTTPBaseURL(baseURL), model.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true,
            apiKeyEnv.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil, maxTurns > 0, maxTurns <= 200,
            contextLength >= 4096, contextLength <= 1_048_576, temperature.map({ $0.isFinite && $0 >= 0 && $0 <= 2 }) ?? true,
            isValidHTTPHeaderMap(headers)
        else {
            throw AgentError.message(
                "Invalid Gemini settings: use an HTTP(S) baseURL, a nonempty model, a valid apiKeyEnv name, 1–200 turns, 4096–1048576 context tokens, temperature 0–2, and valid headers"
            )
        }
    }
}

public struct ProvidersConfiguration: Codable, Sendable, Equatable {
    public var ollama: OllamaConfiguration = .init()
    public var openai: OpenAIConfiguration = .init()
    public var anthropic: AnthropicConfiguration = .init()
    public var gemini: GeminiConfiguration = .init()

    private enum CodingKeys: String, CodingKey, CaseIterable { case ollama, openai, anthropic, gemini }

    public init(
        ollama: OllamaConfiguration = .init(), openai: OpenAIConfiguration = .init(),
        anthropic: AnthropicConfiguration = .init(), gemini: GeminiConfiguration = .init()
    ) {
        self.ollama = ollama
        self.openai = openai
        self.anthropic = anthropic
        self.gemini = gemini
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ProvidersConfiguration()
        ollama = values.contains(.ollama) ? try values.decode(OllamaConfiguration.self, forKey: .ollama) : defaults.ollama
        openai = values.contains(.openai) ? try values.decode(OpenAIConfiguration.self, forKey: .openai) : defaults.openai
        anthropic =
            values.contains(.anthropic)
            ? try values.decode(AnthropicConfiguration.self, forKey: .anthropic) : defaults.anthropic
        gemini = values.contains(.gemini) ? try values.decode(GeminiConfiguration.self, forKey: .gemini) : defaults.gemini
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ollama, forKey: .ollama)
        try container.encode(openai, forKey: .openai)
        try container.encode(anthropic, forKey: .anthropic)
        try container.encode(gemini, forKey: .gemini)
    }

    func validate() throws {
        try ollama.validate()
        try openai.validate()
        try anthropic.validate()
        try gemini.validate()
    }
}

public struct WorkspaceConfiguration: Codable, Sendable, Equatable {
    public var mode: ExecutionMode = .standard
    public var delivery: Delivery = .local
    public var sandbox: SandboxMode = .off
    public var sandboxImage: String?
    public var sandboxEnv: [String] = []
    public var sandboxWritablePaths: [String] = []
    public var sandboxMemory: String?
    public var sandboxCPUs: String?
    public var protectedPaths: [String] = []
    public var inventorySkips: [String]?
    public var secretAllowlist: [String] = []

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case mode, delivery, sandbox, sandboxImage, sandboxEnv, sandboxWritablePaths, sandboxMemory, sandboxCPUs,
            protectedPaths, inventorySkips, secretAllowlist
    }

    public init(
        mode: ExecutionMode = .standard, delivery: Delivery = .local, sandbox: SandboxMode = .off, sandboxImage: String? = nil,
        sandboxEnv: [String] = [], sandboxWritablePaths: [String] = [], sandboxMemory: String? = nil,
        sandboxCPUs: String? = nil, protectedPaths: [String] = [], inventorySkips: [String]? = nil,
        secretAllowlist: [String] = []
    ) {
        self.mode = mode
        self.delivery = delivery
        self.sandbox = sandbox
        self.sandboxImage = sandboxImage
        self.sandboxEnv = sandboxEnv
        self.sandboxWritablePaths = sandboxWritablePaths
        self.sandboxMemory = sandboxMemory
        self.sandboxCPUs = sandboxCPUs
        self.protectedPaths = protectedPaths
        self.inventorySkips = inventorySkips
        self.secretAllowlist = secretAllowlist
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = WorkspaceConfiguration()
        mode = try values.decodeIfPresent(ExecutionMode.self, forKey: .mode) ?? defaults.mode
        delivery = try values.decodeIfPresent(Delivery.self, forKey: .delivery) ?? defaults.delivery
        sandbox = try values.decodeIfPresent(SandboxMode.self, forKey: .sandbox) ?? defaults.sandbox
        sandboxImage = try values.decodeIfPresent(String.self, forKey: .sandboxImage)
        sandboxEnv = try values.decodeIfPresent([String].self, forKey: .sandboxEnv) ?? defaults.sandboxEnv
        sandboxWritablePaths =
            try values.decodeIfPresent([String].self, forKey: .sandboxWritablePaths) ?? defaults.sandboxWritablePaths
        sandboxMemory = try values.decodeIfPresent(String.self, forKey: .sandboxMemory)
        sandboxCPUs = try values.decodeIfPresent(String.self, forKey: .sandboxCPUs)
        protectedPaths = try values.decodeIfPresent([String].self, forKey: .protectedPaths) ?? defaults.protectedPaths
        inventorySkips = try values.decodeIfPresent([String].self, forKey: .inventorySkips)
        secretAllowlist = try values.decodeIfPresent([String].self, forKey: .secretAllowlist) ?? defaults.secretAllowlist
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encode(delivery, forKey: .delivery)
        try container.encode(sandbox, forKey: .sandbox)
        try container.encode(sandboxImage, forKey: .sandboxImage)
        try container.encode(sandboxEnv, forKey: .sandboxEnv)
        try container.encode(sandboxWritablePaths, forKey: .sandboxWritablePaths)
        try container.encode(sandboxMemory, forKey: .sandboxMemory)
        try container.encode(sandboxCPUs, forKey: .sandboxCPUs)
        try container.encode(protectedPaths, forKey: .protectedPaths)
        try container.encode(inventorySkips, forKey: .inventorySkips)
        try container.encode(secretAllowlist, forKey: .secretAllowlist)
    }

    func validate() throws {
        guard inventorySkips?.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true else {
            throw AgentError.message("Invalid empty command or inventory skip in repository configuration")
        }
        guard secretAllowlist.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw AgentError.message("workspace.secretAllowlist entries must be nonempty patterns")
        }
        guard sandboxEnv.allSatisfy({ $0.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil }) else {
            throw AgentError.message("workspace.sandboxEnv entries must be valid environment variable names")
        }
        guard
            sandboxWritablePaths.allSatisfy({ entry in
                let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmed.isEmpty && (trimmed.hasPrefix("/") || trimmed.hasPrefix("~/"))
                    && !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            })
        else { throw AgentError.message("workspace.sandboxWritablePaths entries must be absolute or ~/ paths") }
        if let sandboxMemory {
            guard sandboxMemory.range(of: "^[1-9][0-9]*[bBkKmMgG]?$", options: .regularExpression) != nil else {
                throw AgentError.message("workspace.sandboxMemory must be a size such as 512m or 4g")
            }
        }
        if let sandboxCPUs {
            guard let cpus = Double(sandboxCPUs), cpus.isFinite, cpus > 0, cpus <= 1024 else {
                throw AgentError.message("workspace.sandboxCPUs must be a positive number such as 2 or 1.5")
            }
        }
        if let sandboxImage {
            guard !sandboxImage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                !sandboxImage.unicodeScalars.contains(where: {
                    CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
                })
            else {
                throw AgentError.message("workspace.sandboxImage must be a nonempty container image name without whitespace")
            }
        }
        if sandbox == .container && sandboxImage == nil {
            throw AgentError.message("workspace.sandbox 'container' requires workspace.sandboxImage")
        }
    }
}

public struct StandardModeConfiguration: Codable, Sendable, Equatable {
    public init() {}

    public init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: DynamicCodingKey.self).allKeys.map(\.stringValue).sorted()
        guard keys.isEmpty else {
            let prefix = decoder.codingPath.map(\.stringValue).joined(separator: ".")
            let qualified = prefix.isEmpty ? keys : keys.map { "\(prefix).\($0)" }
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath, debugDescription: "Unknown settings: " + qualified.joined(separator: ", ")))
        }
    }

    public func encode(to encoder: Encoder) throws { _ = encoder.container(keyedBy: DynamicCodingKey.self) }
}

public struct ModesConfiguration: Codable, Sendable, Equatable {
    public var standard: StandardModeConfiguration = .init()
    public var io: IOConfiguration = .init()
    public var tasks: TasksConfiguration = .init()

    private enum CodingKeys: String, CodingKey, CaseIterable { case standard, io, tasks }

    public init(
        standard: StandardModeConfiguration = .init(), io: IOConfiguration = .init(), tasks: TasksConfiguration = .init()
    ) {
        self.standard = standard
        self.io = io
        self.tasks = tasks
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ModesConfiguration()
        standard =
            values.contains(.standard)
            ? try values.decode(StandardModeConfiguration.self, forKey: .standard) : defaults.standard
        io = values.contains(.io) ? try values.decode(IOConfiguration.self, forKey: .io) : defaults.io
        tasks = values.contains(.tasks) ? try values.decode(TasksConfiguration.self, forKey: .tasks) : defaults.tasks
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(standard, forKey: .standard)
        try container.encode(io, forKey: .io)
        try container.encode(tasks, forKey: .tasks)
    }
}

public struct LimitsConfiguration: Codable, Sendable, Equatable {
    public var maxIterations: Int = 1
    public var failureLimit: Int = 3
    public var saturationLimit: Int = AgentDefinition.generic.saturationLimit
    public var timeoutSeconds: Double = 1800
    public var maxChangedFiles: Int = 12
    public var maxPatchBytes: Int = 100_000
    public var strictVerificationGuard: Bool = true
    public var maxTokens: Int?
    public var maxHistoryRecords: Int?

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case maxIterations, failureLimit, saturationLimit, timeoutSeconds, maxChangedFiles, maxPatchBytes,
            strictVerificationGuard, maxTokens, maxHistoryRecords
    }

    public init(
        maxIterations: Int = 1, failureLimit: Int = 3, saturationLimit: Int = AgentDefinition.generic.saturationLimit,
        timeoutSeconds: Double = 1800, maxChangedFiles: Int = 12, maxPatchBytes: Int = 100_000,
        strictVerificationGuard: Bool = true, maxTokens: Int? = nil, maxHistoryRecords: Int? = nil
    ) {
        self.maxIterations = maxIterations
        self.failureLimit = failureLimit
        self.saturationLimit = saturationLimit
        self.timeoutSeconds = timeoutSeconds
        self.maxChangedFiles = maxChangedFiles
        self.maxPatchBytes = maxPatchBytes
        self.strictVerificationGuard = strictVerificationGuard
        self.maxTokens = maxTokens
        self.maxHistoryRecords = maxHistoryRecords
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
        strictVerificationGuard =
            try values.decodeIfPresent(Bool.self, forKey: .strictVerificationGuard) ?? defaults.strictVerificationGuard
        maxTokens = try values.decodeIfPresent(Int.self, forKey: .maxTokens)
        maxHistoryRecords = try values.decodeIfPresent(Int.self, forKey: .maxHistoryRecords)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(maxIterations, forKey: .maxIterations)
        try container.encode(failureLimit, forKey: .failureLimit)
        try container.encode(saturationLimit, forKey: .saturationLimit)
        try container.encode(timeoutSeconds, forKey: .timeoutSeconds)
        try container.encode(maxChangedFiles, forKey: .maxChangedFiles)
        try container.encode(maxPatchBytes, forKey: .maxPatchBytes)
        try container.encode(strictVerificationGuard, forKey: .strictVerificationGuard)
        try container.encode(maxTokens, forKey: .maxTokens)
        try container.encode(maxHistoryRecords, forKey: .maxHistoryRecords)
    }

    func validate() throws {
        guard maxIterations > 0, failureLimit > 0, saturationLimit > 0, timeoutSeconds.isFinite, timeoutSeconds > 0,
            timeoutSeconds <= 86400, maxChangedFiles > 0, maxChangedFiles <= 100, maxPatchBytes >= 1_000,
            maxPatchBytes <= 10_000_000, maxTokens.map({ $0 > 0 }) ?? true, maxHistoryRecords.map({ $0 > 0 }) ?? true
        else { throw AgentError.message("Invalid limits in repository configuration") }
    }
}

public struct IOConfiguration: Codable, Sendable, Equatable {
    public var inputDir: String = "input"
    public var outputDir: String = "output"

    private enum CodingKeys: String, CodingKey, CaseIterable { case inputDir, outputDir }

    public init(inputDir: String = "input", outputDir: String = "output") {
        self.inputDir = inputDir
        self.outputDir = outputDir
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = IOConfiguration()
        inputDir = try values.decodeIfPresent(String.self, forKey: .inputDir) ?? defaults.inputDir
        outputDir = try values.decodeIfPresent(String.self, forKey: .outputDir) ?? defaults.outputDir
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(inputDir, forKey: .inputDir)
        try container.encode(outputDir, forKey: .outputDir)
    }

    func validate() throws {
        for path in [inputDir, outputDir] { try WorkspaceFiles.validateRelativeDirectory(path) }
        let input = URL(fileURLWithPath: "/").appendingPathComponent(inputDir).standardizedFileURL.path
        let output = URL(fileURLWithPath: "/").appendingPathComponent(outputDir).standardizedFileURL.path
        guard input != output, !input.hasPrefix(output + "/"), !output.hasPrefix(input + "/") else {
            throw AgentError.message("Input and output paths must not overlap")
        }
    }
}

public struct TasksConfiguration: Codable, Sendable, Equatable {
    public var tasksDir: String = "tasks"
    public var generateReports: Bool = true

    private enum CodingKeys: String, CodingKey, CaseIterable { case tasksDir, generateReports }

    public init(tasksDir: String = "tasks", generateReports: Bool = true) {
        self.tasksDir = tasksDir
        self.generateReports = generateReports
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = TasksConfiguration()
        tasksDir = try values.decodeIfPresent(String.self, forKey: .tasksDir) ?? defaults.tasksDir
        generateReports = try values.decodeIfPresent(Bool.self, forKey: .generateReports) ?? defaults.generateReports
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tasksDir, forKey: .tasksDir)
        try container.encode(generateReports, forKey: .generateReports)
    }

    func validate() throws { try WorkspaceFiles.validateRelativeDirectory(tasksDir) }
}
