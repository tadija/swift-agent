// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "SwiftAgent", platforms: [.macOS(.v13)],
    products: [
        .library(name: "SwiftAgentKit", targets: ["SwiftAgentKit"]), .executable(name: "swag", targets: ["swag"]),
        .plugin(name: "AgentProductPlugin", targets: ["AgentProductPlugin"]),
    ],
    targets: [
        .target(name: "ProcessSupport"),
        .target(name: "SwiftAgentKit", dependencies: ["ProcessSupport"], exclude: ["Templates"], plugins: ["TemplatePlugin"]),
        .executableTarget(name: "TemplateGenerator"),
        .plugin(name: "TemplatePlugin", capability: .buildTool(), dependencies: ["TemplateGenerator"]),
        .executableTarget(name: "ProductMetadataGenerator"),
        .plugin(
            name: "AgentProductPlugin", capability: .buildTool(),
            dependencies: ["ProductMetadataGenerator", "TemplateGenerator"]),
        .executableTarget(
            name: "swag", dependencies: ["SwiftAgentKit"], exclude: ["agent.json"], plugins: ["AgentProductPlugin"]),
        .testTarget(name: "BuildToolTests", dependencies: ["TemplateGenerator", "ProductMetadataGenerator"]),
        .testTarget(name: "SwiftAgentPublicTests", dependencies: ["SwiftAgentKit"]),
        .testTarget(name: "SwiftAgentTests", dependencies: ["SwiftAgentKit"]),
    ])
