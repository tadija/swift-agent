import Foundation
import PackagePlugin

@main struct AgentProductPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let metadata = target.directoryURL.appendingPathComponent("agent.json")
        guard FileManager.default.fileExists(atPath: metadata.path) else {
            Diagnostics.error("AgentProductPlugin requires agent.json in target \(target.name): \(metadata.path)")
            return []
        }
        let productOutput = context.pluginWorkDirectoryURL.appendingPathComponent("EmbeddedProduct.swift")
        let stampOutput = context.pluginWorkDirectoryURL.appendingPathComponent("BuildStamp")
        // Use the plugin's own source location, including when consumed remotely.
        let stampScript = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("stamp.sh")
        let fields = (try? JSONSerialization.jsonObject(with: Data(contentsOf: metadata))) as? [String: Any]
        var commands: [Command] = []
        // Explicit builds must not pick up clock-dependent generated source.
        // Validation remains the metadata generator's responsibility.
        if fields?["build"] as? String == nil {
            commands.append(
                .prebuildCommand(
                    displayName: "AgentProductPlugin: build identity for \(target.name)",
                    executable: URL(fileURLWithPath: "/bin/sh"),
                    arguments: [stampScript.path, context.package.directoryURL.path, stampOutput.path],
                    outputFilesDirectory: stampOutput))
        }
        commands.append(
            .buildCommand(
                displayName: "AgentProductPlugin: metadata for \(target.name)",
                executable: try context.tool(named: "ProductMetadataGenerator").url,
                arguments: [metadata.path, productOutput.path, "--automatic-build"], inputFiles: [metadata],
                outputFiles: [productOutput]))

        let mission = target.directoryURL.appendingPathComponent("prompt.md")
        if FileManager.default.fileExists(atPath: mission.path) {
            let missionOutput = context.pluginWorkDirectoryURL.appendingPathComponent("EmbeddedMission.swift")
            commands.append(
                .buildCommand(
                    displayName: "AgentProductPlugin: mission for \(target.name)",
                    executable: try context.tool(named: "TemplateGenerator").url,
                    arguments: ["--mission", mission.path, missionOutput.path], inputFiles: [mission],
                    outputFiles: [missionOutput]))
        }
        let templates = target.directoryURL.appendingPathComponent("Templates")
        // When consumed remotely the schema lives beside the plugin, not in the consumer package.
        let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let bundled = packageRoot.appendingPathComponent("Sources/SwiftAgentKit/Templates")
        let templateOutput = context.pluginWorkDirectoryURL.appendingPathComponent("EmbeddedTemplates.swift")
        let files =
            FileManager.default.fileExists(atPath: templates.path)
            ? try FileManager.default.subpathsOfDirectory(atPath: templates.path).map { templates.appendingPathComponent($0) }
            : []
        commands.append(
            .buildCommand(
                displayName: "AgentProductPlugin: templates for \(target.name)",
                executable: try context.tool(named: "TemplateGenerator").url,
                arguments: [templates.path, bundled.path, templateOutput.path, "product"],
                inputFiles: files + [bundled.appendingPathComponent("catalog.json")], outputFiles: [templateOutput]))
        return commands
    }
}
