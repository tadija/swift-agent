import Foundation

/// Embedded project templates; enabled only by the generic executable.
struct Scaffolding {
    static let help = """
        Usage: swift-agent init IDENTIFIER [--name NAME] [--directory PATH] [--repository URL]
        Generate a specialized agent package without network access.
        IDENTIFIER: lowercase ASCII letter followed by letters, digits, or hyphens.
        Defaults: title-cased identifier, ./IDENTIFIER, source updates disabled.
        With no arguments, init creates runtime configuration.
        """

    static func generate(
        arguments: [String], version: String, directory: URL,
        write: (Data, URL) throws -> Void = { try $0.write(to: $1, options: .withoutOverwriting) }
    ) throws -> URL {
        guard let identifier = arguments.first, identifier.range(of: "^[a-z][a-z0-9-]*$", options: .regularExpression) != nil,
            identifier != "swift-agent"
        else { throw AgentError.message("Use an agent identifier such as my-agent (not swift-agent)") }
        var options: [String: String] = [:]
        var index = 1
        while index < arguments.count {
            let key = arguments[index]
            guard ["--name", "--directory", "--repository"].contains(key), options[key] == nil, index + 1 < arguments.count,
                !arguments[index + 1].isEmpty
            else { throw AgentError.message("Invalid or repeated init option: \(key)") }
            options[key] = arguments[index + 1]
            index += 2
        }
        let name = options["--name"] ?? identifier.split(separator: "-").map { $0.capitalized }.joined(separator: " ")
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !name.contains(where: { "<>".contains($0) }),
            !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw AgentError.message("Product name must be nonblank without angle brackets or control characters") }
        guard version.range(of: "^[0-9]+\\.[0-9]+\\.[0-9]+$", options: .regularExpression) != nil else {
            throw AgentError.message("Scaffolding requires a release version")
        }
        var metadata: [String: Any] = [
            "name": name, "executableName": identifier, "version": "0.1.0", "mode": "local", "layout": "standard",
            "gitAction": "commit",
        ]
        if let repository = options["--repository"] {
            _ = try SourceUpdateConfiguration(repository: repository)
            metadata["update"] = ["repository": repository]
        }
        let path = options["--directory"] ?? identifier
        guard !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AgentError.message("Destination must not contain control characters")
        }
        let destination =
            (NSString(string: path).isAbsolutePath ? URL(fileURLWithPath: path) : directory.appendingPathComponent(path))
            .standardizedFileURL
        let fm = FileManager.default
        // Listing the parent also detects dangling symlinks at the destination.
        let parent = destination.deletingLastPathComponent()
        guard !(try fm.contentsOfDirectory(atPath: parent.path)).contains(destination.lastPathComponent) else {
            throw AgentError.message("Destination already exists: \(destination.path)")
        }
        let staging = parent.appendingPathComponent(".swift-agent-init-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let source = "Sources/\(identifier)"
        try fm.createDirectory(at: staging.appendingPathComponent(source), withIntermediateDirectories: true)
        let manifest = """
            // swift-tools-version: 6.4
            import PackageDescription
            let package = Package(
                name: "\(identifier)",
                platforms: [.macOS(.v13)],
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
            let agent = AgentDefinition(
                name: product.name, executableName: product.executableName, mission: EmbeddedMission.prompt,
                commitIdentity: product.gitIdentity, defaultMode: product.mode.flatMap(DeliveryMode.init(rawValue:)) ?? .local,
                defaultBranch: product.gitBranch, defaultGitAction: product.gitAction.flatMap(GitAction.init(rawValue:)) ?? .commit,
                defaultLayout: product.layout.flatMap(WorkspaceLayout.init(rawValue:)) ?? .standard)
            do {
                let update = try product.update.map { try SourceUpdateConfiguration(repository: $0.repository, reference: $0.reference) }
                exit(AgentCLI.run(agent: agent, version: product.displayVersion, sourceUpdate: update))
            } catch {
                print(error)
                exit(1)
            }
            """
        let mission = """
            # Objective
            Improve one unclear or missing usage example in this repository.

            ## Priorities
            - Focus on the first steps a new user needs.
            - Keep examples concise and consistent with the implementation.

            ## Constraints
            - Preserve public behavior and the project's writing style.
            - Avoid documenting speculative features.
            """
        let updates =
            options["--repository"] == nil
            ? "Source updates are disabled. Add an `update` object with a `repository` URL to `\(source)/agent.json` and rebuild to enable them."
            : "Run `\(identifier) update` after installation to rebuild from the configured repository's `main` branch."
        let readme = """
            # \(identifier)

            A specialized repository agent built with SwiftAgent. Edit `\(source)/prompt.md`
            to define its objective, priorities, and constraints. Product identity and version
            live in `\(source)/agent.json`.

            Requires Swift 6.4+, Git, and macOS 13+ or Linux. Building resolves the SwiftAgent dependency.

            ```sh
            swift run \(identifier) --help
            swift build -c release
            mkdir -p "$HOME/.local/bin"
            cp "$(swift build -c release --show-bin-path)/\(identifier)" "$HOME/.local/bin/"
            export PATH="$HOME/.local/bin:$PATH"
            cd /path/to/your/project
            \(identifier) run
            ```

            Install and authenticate a supported coding agent CLI (or configure Ollama) before running.
            Swift packages use `swift test` automatically. For other projects, set `verification`
            commands in `\(identifier).json` in the target repository. Run `\(identifier) init` there
            to create runtime defaults, and `\(identifier) doctor` to check setup.
            Runtime settings override product defaults; they are separate from build-time `agent.json`.
            Changes stay local by default. Ordinary directories need no Git; standard local runs
            execute directly and unsuccessful iterations can leave edits. Use Git for stronger isolation
            and recovery. Use `--layout io` for source material in `input/` and deliverables in `output/`;
            existing output is refined and input is preserved. Layout and delivery are independent:
            `--layout tasks` processes finite Markdown assignments in `tasks/`, resuming `tasks/wip/`
            before claiming another task. `--reviewer NAME` adds independent evaluation;
            `--format jsonl` emits lifecycle events for scripts.
            `--mode git --action commit|push|pr` works with every layout.
            The installed executable embeds its mission and metadata and needs no source checkout.
            Rebuild after editing the mission or metadata.

            \(updates)

            See [SwiftAgent documentation](https://github.com/tadija/swift-agent#readme)
            for harnesses, verification, delivery modes, and source updates.
            """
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
