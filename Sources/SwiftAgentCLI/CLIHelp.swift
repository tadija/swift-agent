/// Product-specific copy used alongside the shared command and option reference.
public struct CLIHelp: Sendable {
    public let overview: String?
    public let summary: String
    public let examples: [String]?
    public let documentationURL: String

    /// Examples are complete command lines. Nil uses the generic mission examples.
    public init(summary: String = "iterative workspace automation.", examples: [String]? = nil,
                documentationURL: String = "https://github.com/tadija/swift-agent/tree/main/Docs",
                overview: String? = nil) {
        self.overview = overview
        self.summary = summary
        self.examples = examples
        self.documentationURL = documentationURL
    }
}
