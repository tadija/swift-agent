import SwiftAgentKit

#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

let product = EmbeddedProduct.metadata
let agent = AgentDefinition(
    name: product.name, executableName: product.executableName, commitIdentity: product.gitIdentity,
    defaultDelivery: product.delivery.flatMap(Delivery.init(rawValue:)) ?? .local, defaultBranch: product.gitBranch,
    defaultGitAction: product.gitAction.flatMap(GitAction.init(rawValue:)) ?? .commit,
    defaultMode: product.mode.flatMap(ExecutionMode.init(rawValue:)) ?? .standard)
do {
    let update = try product.update.map { try SourceUpdateConfiguration(repository: $0.repository, reference: $0.reference) }
    exit(AgentCLI.run(agent: agent, version: product.displayVersion, sourceUpdate: update, scaffoldingVersion: product.version))
} catch {
    print(error)
    exit(1)
}
