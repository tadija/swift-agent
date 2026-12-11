import XCTest
@testable import SwiftAgentKit

final class ScaffoldingTests: XCTestCase {
    func testGenerationAndValidation() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        func generate(_ args: [String]) throws -> URL {
            try Scaffolding.generate(arguments: args, version: "0.2.0", directory: root)
        }
        var writes = 0
        XCTAssertThrowsError(
            try AgentProject.generate(
                identifier: "failed", name: nil, at: root.appendingPathComponent("failed"), dependencyVersion: "0.2.0",
                repository: nil
            ) { data, url in
                writes += 1
                if writes == 2 { throw CocoaError(.fileWriteOutOfSpace) }
                try data.write(to: url)
            })
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
        let first = try generate(["my-agent"])
        let second = try generate(["my-agent", "--directory", "second"])
        let files = [
            "Package.swift", "README.md", ".gitignore", "Sources/my-agent/main.swift", "Sources/my-agent/prompt.md",
            "Sources/my-agent/agent.json",
        ]
        for file in files {
            XCTAssertEqual(
                try Data(contentsOf: first.appendingPathComponent(file)),
                try Data(contentsOf: second.appendingPathComponent(file)))
        }
        let manifest = try String(contentsOf: first.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertTrue(manifest.contains(".upToNextMinor(from: \"0.2.0\")"))
        let next = try Scaffolding.generate(arguments: ["next"], version: "0.2.1", directory: root)
        XCTAssertTrue(
            try String(contentsOf: next.appendingPathComponent("Package.swift"), encoding: .utf8).contains("from: \"0.2.1\""))
        let defaults =
            try JSONSerialization.jsonObject(
                with: Data(contentsOf: first.appendingPathComponent("Sources/my-agent/agent.json"))) as! [String: Any]
        XCTAssertNil(defaults["update"])
        XCTAssertEqual(defaults["name"] as? String, "My Agent")
        let custom = try generate([
            "custom", "--name", "Écrire \"Swift\" \\ tools", "--repository", "https://github.com/example/custom",
        ])
        let json =
            try JSONSerialization.jsonObject(with: Data(contentsOf: custom.appendingPathComponent("Sources/custom/agent.json")))
            as! [String: Any]
        XCTAssertEqual(json["name"] as? String, "Écrire \"Swift\" \\ tools")
        XCTAssertEqual(json["version"] as? String, "0.1.0")
        XCTAssertNotNil(json["update"])
        for args in [
            ["bad", "--name", "Bad <identity>"], ["my-agent"], ["../bad"], ["-bad"], ["swag"], ["bad", "--name", "\n"],
            ["bad", "--repository", "invalid"], ["bad", "--directory", "missing/child"], ["bad", "--unknown", "x"],
            ["bad", "--name", "one", "--name", "two"],
        ] { XCTAssertThrowsError(try generate(args), "\(args)") }
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("dangling").path, withDestinationPath: "/missing-target")
        XCTAssertThrowsError(try generate(["dangling"]))
        XCTAssertEqual(
            Set(try fm.contentsOfDirectory(atPath: root.path)), Set(["my-agent", "second", "custom", "dangling", "next"]))
    }
}
