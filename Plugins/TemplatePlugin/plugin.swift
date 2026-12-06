import Foundation
import PackagePlugin

@main struct TemplatePlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let root = target.directoryURL.appendingPathComponent("Templates")
        let output = context.pluginWorkDirectoryURL.appendingPathComponent("EmbeddedTemplateSources.swift")
        let inputs = try FileManager.default.subpathsOfDirectory(atPath: root.path).map { root.appendingPathComponent($0) }
        return [
            .buildCommand(
                displayName: "Embed SwiftAgent templates", executable: try context.tool(named: "TemplateGenerator").url,
                arguments: [root.path, root.path, output.path, "library"], inputFiles: inputs, outputFiles: [output])
        ]
    }
}
