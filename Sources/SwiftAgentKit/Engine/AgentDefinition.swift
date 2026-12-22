/// Product identity and baseline settings for an iterative workspace agent.
/// Configuration applies runtime overrides. No mission is assumed.
public struct AgentDefinition: Sendable {
    public let name: String
    public let executableName: String

    public let templates: TemplateCatalog
    public let mission: String?
    public let completion: String?

    public let mode: ExecutionMode
    public let tasks: Bool
    public let delivery: Delivery
    public let saturationLimit: Int

    public let gitIdentity: String
    public let gitBranch: String?
    public let gitAction: GitAction

    public init(
        name: String, executableName: String, mission: String? = nil, gitIdentity: String? = nil, saturationLimit: Int = 2,
        delivery: Delivery = .local, gitBranch: String? = nil, gitAction: GitAction = .commit, mode: ExecutionMode = .standard,
        tasks: Bool = false, completion: String? = nil, templates: TemplateCatalog = .bundled
    ) {
        precondition(!name.isEmpty)
        precondition(
            !executableName.isEmpty && executableName != "." && executableName != ".."
                && executableName.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        precondition(saturationLimit > 0)
        self.templates = templates
        self.name = name
        self.executableName = executableName
        self.mission = mission
        self.completion = completion
        self.mode = mode
        self.tasks = tasks
        self.delivery = delivery
        self.saturationLimit = saturationLimit
        self.gitIdentity = gitIdentity ?? "\(name) <\(executableName)@localhost>"
        self.gitBranch = gitBranch
        self.gitAction = gitAction
    }

    public static let generic = AgentDefinition(name: "Swift Agent", executableName: "swag")
}
