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
                    executable: try context.tool(named: "EmbedMissionGenerator").url,
                    arguments: [mission.path, missionOutput.path], inputFiles: [mission], outputFiles: [missionOutput]))
        }
        return commands
    }
}
