/// Identity and defaults for an iterative workspace agent. No mission is assumed.
public struct AgentDefinition: Sendable {
    public let defaultGitAction: GitAction
    public let defaultLayout: WorkspaceLayout
    public let defaultMode: DeliveryMode
    public let defaultBranch: String?
    public let name: String
    public let executableName: String
    public let mission: String?
    public let completionCriteria: String?
    public let commitIdentity: String
    public let stateNamespace: String
    public let consecutiveNoCandidateLimit: Int

    public init(name: String, executableName: String, mission: String? = nil,
                commitIdentity: String? = nil,
                stateNamespace: String? = nil, consecutiveNoCandidateLimit: Int = 2,
                defaultMode: DeliveryMode = .local, defaultBranch: String? = nil,
                defaultGitAction: GitAction = .commit, defaultLayout: WorkspaceLayout = .standard, completionCriteria: String? = nil) {
        precondition(!name.isEmpty)
        for component in [executableName, stateNamespace ?? executableName] {
            precondition(!component.isEmpty && component != "." && component != ".." &&
                         component.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        }
        precondition(consecutiveNoCandidateLimit > 0)
        self.defaultMode = defaultMode
        self.defaultGitAction = defaultGitAction
        self.defaultLayout = defaultLayout
        self.defaultBranch = defaultBranch
        self.name = name
        self.executableName = executableName
        self.mission = mission
        self.completionCriteria = completionCriteria
        self.commitIdentity = commitIdentity ?? "\(name) <\(executableName)@localhost>"
        self.stateNamespace = stateNamespace ?? executableName
        self.consecutiveNoCandidateLimit = consecutiveNoCandidateLimit
    }

    public static let generic = AgentDefinition(name: "Swift Agent", executableName: "swift-agent")
}
