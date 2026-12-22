import Foundation

/// Generates a standalone Swift package from the embedded product templates.
public enum AgentProject {
    public static func generate(
        identifier: String, name: String? = nil, at destination: URL, dependencyVersion version: String,
        repository: String? = nil, templates: TemplateCatalog = .bundled
    ) throws -> URL {
        try generate(
            identifier: identifier, name: name, at: destination, dependencyVersion: version, repository: repository,
            templates: templates, write: { try $0.write(to: $1, options: .withoutOverwriting) })
    }

    static func generate(
        identifier: String, name: String?, at destination: URL, dependencyVersion version: String, repository: String?,
        templates: TemplateCatalog = .bundled, write: (Data, URL) throws -> Void
    ) throws -> URL {
        guard identifier.range(of: "^[a-z][a-z0-9-]*$", options: .regularExpression) != nil, identifier != "swag" else {
            throw AgentError.message("Use an agent identifier such as my-agent (not swag)")
        }
        let name = name ?? identifier.split(separator: "-").map { $0.capitalized }.joined(separator: " ")
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !name.contains(where: { "<>".contains($0) }),
            !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw AgentError.message("Product name must be nonblank without angle brackets or control characters") }
        guard version.range(of: "^[0-9]+\\.[0-9]+\\.[0-9]+$", options: .regularExpression) != nil else {
            throw AgentError.message("Scaffolding requires a release version")
        }
        var metadata: [String: Any] = [
            "name": name, "executableName": identifier, "version": "0.1.0", "delivery": "local", "mode": "standard",
            "gitAction": "commit",
        ]
        if let repository {
            _ = try SourceUpdateConfiguration(repository: repository)
            metadata["update"] = ["repository": repository]
        }
        let fm = FileManager.default
        // Listing the parent also detects dangling symlinks at the destination.
        let parent = destination.deletingLastPathComponent()
        guard !(try fm.contentsOfDirectory(atPath: parent.path)).contains(destination.lastPathComponent) else {
            throw AgentError.message("Destination already exists: \(destination.path)")
        }
        let staging = parent.appendingPathComponent(".swag-init-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let source = "Sources/\(identifier)"
        try fm.createDirectory(at: staging.appendingPathComponent(source), withIntermediateDirectories: true)
        let manifest = """
            // swift-tools-version: 6.1
            import PackageDescription
            let package = Package(
                name: "\(identifier)",
                platforms: [.macOS(.v15)],
                products: [.executable(name: "\(identifier)", targets: ["\(identifier)"])],
                dependencies: [.package(url: "https://github.com/tadija/swift-agent.git", .upToNextMinor(from: "\(version)"))],
                targets: [.executableTarget(
                    name: "\(identifier)",
                    dependencies: [.product(name: "SwiftAgentKit", package: "swift-agent")],
                    exclude: ["agent.json", "prompt.md"],
                    plugins: [.plugin(name: "AgentProductPlugin", package: "swift-agent")]
                )]
            )
            """
        let main = """
            import SwiftAgentKit

            #if os(Linux)
                import Glibc
            #else
                import Darwin
            #endif

            let product = EmbeddedProduct.metadata
            do {
                let agent = AgentDefinition(
                    name: product.name, executableName: product.executableName, mission: EmbeddedMission.prompt,
                    gitIdentity: product.gitIdentity, delivery: product.delivery.flatMap(Delivery.init(rawValue:)) ?? .local,
                    gitBranch: product.gitBranch, gitAction: product.gitAction.flatMap(GitAction.init(rawValue:)) ?? .commit,
                    mode: product.mode.flatMap(ExecutionMode.init(rawValue:)) ?? .standard,
                    tasks: product.tasks ?? false,
                    templates: try TemplateCatalog(overrides: EmbeddedTemplates.overrides))
                let update = try product.update.map { try SourceUpdateConfiguration(repository: $0.repository, reference: $0.reference) }
                exit(await AgentCLI.run(agent: agent, version: product.displayVersion, sourceUpdate: update))
            } catch {
                print(error)
                exit(1)
            }
            """
        let mission = templates.renderKnown("projects.mission")
        let updates =
            repository == nil
            ? "Source updates are disabled. Add an `update` object with a `repository` URL to `\(source)/agent.json` and rebuild to enable them."
            : "Run `\(identifier) update` after installation to rebuild from the configured repository's `main` branch."
        let readme = templates.renderKnown(
            "projects.readme", values: ["identifier": identifier, "source": source, "updates": updates])
        for (path, text) in [
            "Package.swift": manifest, "\(source)/main.swift": main, "\(source)/prompt.md": mission, "README.md": readme,
            ".gitignore": ".build/\n.swiftpm/",
        ] { try write(Data((text + "\n").utf8), staging.appendingPathComponent(path)) }
        var json = try JSONSerialization.data(
            withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        json.append(10)
        try write(json, staging.appendingPathComponent("\(source)/agent.json"))
        try fm.moveItem(at: staging, to: destination)
        return destination
    }
}
