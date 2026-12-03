// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "SwiftAgent", platforms: [.macOS(.v13)],
    products: [
        .library(name: "SwiftAgentKit", targets: ["SwiftAgentKit"]), .executable(name: "swift-agent", targets: ["swift-agent"]),
        .plugin(name: "AgentProductPlugin", targets: ["AgentProductPlugin"]),
    ],
    targets: [
        .target(name: "ProcessSupport"), .target(name: "SwiftAgentKit", dependencies: ["ProcessSupport"]),
        .executableTarget(name: "EmbedMissionGenerator"), .executableTarget(name: "ProductMetadataGenerator"),
        .plugin(
            name: "AgentProductPlugin", capability: .buildTool(),
            dependencies: ["ProductMetadataGenerator", "EmbedMissionGenerator"]),
        .executableTarget(
            name: "swift-agent", dependencies: ["SwiftAgentKit"], exclude: ["agent.json"], plugins: ["AgentProductPlugin"]),
        .testTarget(name: "BuildToolTests", dependencies: ["EmbedMissionGenerator", "ProductMetadataGenerator"]),
        .testTarget(name: "SwiftAgentPublicTests", dependencies: ["SwiftAgentKit"]),
        .testTarget(name: "SwiftAgentTests", dependencies: ["SwiftAgentKit"]),
    ])
