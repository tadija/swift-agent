import SwiftAgentKit

#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

let product = EmbeddedProduct.metadata
do {
    let agent = AgentDefinition(
        name: product.name, executableName: product.executableName, gitIdentity: product.gitIdentity,
        delivery: product.delivery.flatMap(Delivery.init(rawValue:)) ?? .local, gitBranch: product.gitBranch,
        gitAction: product.gitAction.flatMap(GitAction.init(rawValue:)) ?? .commit,
        mode: product.mode.flatMap(ExecutionMode.init(rawValue:)) ?? .standard,
        templates: try TemplateCatalog(overrides: EmbeddedTemplates.overrides))
    let update = try product.update.map { try SourceUpdateConfiguration(repository: $0.repository, reference: $0.reference) }
    exit(
        await AgentCLI.run(
            agent: agent, version: product.displayVersion, sourceUpdate: update, scaffoldingVersion: product.version))
} catch {
    print(error)
    exit(1)
}
