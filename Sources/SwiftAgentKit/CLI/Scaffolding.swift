import Foundation

/// Argument parsing for project generation in the generic executable.
struct Scaffolding {
    static let help = """
        Usage: swag init IDENTIFIER [--name NAME] [--directory PATH] [--repository URL]
               swag init [--preset auto|swift|rust|go|python|node]
        Generate a specialized agent package without network access.
        IDENTIFIER: lowercase ASCII letter followed by letters, digits, or hyphens.
        Defaults: title-cased identifier, ./IDENTIFIER, source updates disabled.
        With no arguments or --preset, init creates runtime configuration (swag.json).
        """

    static func generate(
        arguments rawArguments: [String], version: String, directory: URL, templates: TemplateCatalog = .bundled
    ) throws -> URL {
        let arguments = CLIOptions.normalize(rawArguments)
        guard let identifier = arguments.first else { throw AgentError.message("Missing agent identifier") }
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
        let path = options["--directory"] ?? identifier
        guard !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AgentError.message("Destination must not contain control characters")
        }
        let destination =
            (NSString(string: path).isAbsolutePath ? URL(fileURLWithPath: path) : directory.appendingPathComponent(path))
            .standardizedFileURL
        return try AgentProject.generate(
            identifier: identifier, name: options["--name"], at: destination, dependencyVersion: version,
            repository: options["--repository"], templates: templates)
    }
}
