import Foundation
import XCTest
@testable import EmbedMissionGenerator
@testable import ProductMetadataGenerator

final class GenerationTests: XCTestCase {
    func testApplicationDeliveryDefaults() throws {
        let product = try metadata(["mode": "git", "gitAction": "commit", "gitBranch": "example-agent"])
        XCTAssertEqual(product.mode, "git")
        XCTAssertEqual(product.gitBranch, "example-agent")
        XCTAssertTrue(product.source.contains("let mode: String?"))
        XCTAssertTrue(product.source.contains("gitBranch: " + ProductMetadataGenerator.swiftString("example-agent")))
        XCTAssertNil(try metadata().mode)
        for mode in ["branch", "", "unknown"] {
            XCTAssertThrowsError(try metadata(["mode": mode]))
        }
        for branch in ["", "-main", "has space", "line\nbreak"] {
            XCTAssertThrowsError(try metadata(["gitBranch": branch]))
        }
    }

    func testIndependentLayoutAndGitActionMetadata() throws {
        for mode in ["local", "git"] {
            for layout in ["standard", "io", "tasks"] {
                for action in ["commit", "push", "pr"] {
                    let product = try metadata(["mode": mode, "layout": layout, "gitAction": action])
                    XCTAssertEqual(product.gitAction, action)
                    XCTAssertEqual(product.layout, layout)
                    XCTAssertTrue(product.source.contains("let layout: String?"))
                }
            }
        }
        for mode in ["commit", "push", "pr"] {
            XCTAssertThrowsError(try metadata(["mode": mode]))
        }
        XCTAssertThrowsError(try metadata(["push": true]))
        XCTAssertThrowsError(try metadata(["branch": "main"]))
        XCTAssertThrowsError(try metadata(["commitIdentity": "git"]))
        XCTAssertThrowsError(try metadata(["layout": "other"]))
        XCTAssertThrowsError(try metadata(["gitAction": "other"]))
    }

    private func metadata(_ fields: [String: Any] = [:]) throws -> ProductMetadata {
        var object: [String: Any] = ["name": "Documentation Agent", "version": "0.2.0", "executableName": "doc-agent"]
        object.merge(fields) { _, new in new }
        return try ProductMetadata.parse(JSONSerialization.data(withJSONObject: object))
    }

    func testMetadataSupportsSemVerAndOptionalBuild() throws {
        for version in ["0.0.0", "12.34.56", "0.2.0-rc.1", "1.0.0+build.01", "1.0.0-alpha-beta.0+sha.123"] {
            XCTAssertEqual(try metadata(["version": version]).version, version)
        }
        XCTAssertNil(try metadata().build)
        XCTAssertNil(try metadata(["build": NSNull()]).build)
        XCTAssertEqual(try metadata(["build": "5475660"]).build, "5475660")
    }

    func testAutomaticBuildUsesGeneratedStampUnlessExplicit() throws {
        XCTAssertTrue(try metadata().source(automaticBuild: true).contains("build: EmbeddedBuild.stamp"))
        XCTAssertTrue(try metadata(["build": NSNull()]).source(automaticBuild: true).contains("build: EmbeddedBuild.stamp"))
        let explicit = try metadata(["build": "release-check"])
        XCTAssertFalse(explicit.source(automaticBuild: true).contains("EmbeddedBuild.stamp"))
        XCTAssertTrue(explicit.source(automaticBuild: true).contains("build: " + ProductMetadataGenerator.swiftString("release-check")))
        XCTAssertTrue(try metadata().source.contains("build: nil"))
    }

    func testMetadataRejectsInvalidValuesTypesMissingFieldsAndRuntimeSettings() throws {
        for fields: [String: Any] in [
            ["name": " \n"], ["name": "Name\nOther"], ["name": 1], ["version": NSNull()],
            ["executableName": ""], ["executableName": "../agent"], ["executableName": "agent tool"],
            ["executableName": "é"], ["gitIdentity": []],
            ["build": ""], ["build": "\n"], ["build": 42], ["harness": "codex"], ["prompt": "prompt.md"], ["maxIterations": 2]
        ] {
            XCTAssertThrowsError(try metadata(fields), "\(fields)")
        }
        for version in ["", "0.2", "v0.2.0", "01.2.0", "1.02.0", "1.2.03", "1.0.0-01", "1.0.0-", "1.0.0+", "1.0.0\n", "1.0.0 extra"] {
            XCTAssertThrowsError(try metadata(["version": version]), version)
        }
        for data in [Data("[]".utf8), Data("null".utf8), Data("{}".utf8), Data("{invalid}".utf8)] {
            XCTAssertThrowsError(try ProductMetadata.parse(data))
        }
        for missing in ["name", "version", "executableName"] {
            var fields = ["name": "Agent", "version": "1.0.0", "executableName": "agent"]
            fields.removeValue(forKey: missing)
            XCTAssertThrowsError(try ProductMetadata.parse(JSONEncoder().encode(fields)))
        }
    }

    func testOptionalGitIdentity() throws {
        XCTAssertNil(try metadata().gitIdentity)
        XCTAssertNil(try metadata(["gitIdentity": NSNull()]).gitIdentity)
        XCTAssertTrue(try metadata().source.contains("gitIdentity: nil"))
        for identity in ["git", "Scout <scout@localhost>", "Café 🏕️ \"Scout\" \\ name <scout@example.com>"] {
            let product = try metadata(["gitIdentity": identity])
            XCTAssertEqual(product.gitIdentity, identity)
            XCTAssertTrue(product.source.contains("let gitIdentity: String?"))
            XCTAssertTrue(product.source.contains("gitIdentity: " + ProductMetadataGenerator.swiftString(identity)))
        }
        for identity: Any in ["", " ", "Scout", "git ", "<scout@localhost>", "Scout <>",
                              "Scout <bad email>", "Scout <nested<email>>", "Scout\n <scout@localhost>",
                              "Scout <scout@localhost>\u{0000}", 42, false, []] {
            XCTAssertThrowsError(try metadata(["gitIdentity": identity]), "\(identity)")
        }
    }

    func testOptionalSourceMetadata() throws {
        XCTAssertNil(try metadata().update)
        XCTAssertNil(try metadata(["update": NSNull()]).update)
        let product = try metadata(["update": ["repository": "https://example.com/source"]])
        XCTAssertEqual(product.update?.repository, "https://example.com/source")
        XCTAssertTrue(product.source.contains("let update: Update?"))
        XCTAssertFalse(product.source.contains("import SwiftAgent"))
        XCTAssertTrue(product.source.contains(ProductMetadataGenerator.swiftString("main")))
        XCTAssertEqual(try metadata(["update": ["repository": "file:///tmp/source", "reference": "refs/tags/v1"]]).update?.reference, "refs/tags/v1")
        for update: Any in [false, [:], ["repository": "relative"], ["repository": "https://example.com/source", "reference": "-bad"], ["repository": "https://example.com/source", "branch": "main"]] {
            XCTAssertThrowsError(try metadata(["update": update]))
        }
    }

    func testMissionRejectsEmptyWhitespaceAndInvalidUTF8() {
        for data in [Data(), Data(" \n\t".utf8), Data([0xff, 0xfe])] {
            XCTAssertThrowsError(try missionSource(data))
        }
    }

    func testGeneratedSourcesAreDeterministicAndPathIndependent() throws {
        let prompt = "# Mission: café 🏕️\r\nPreserve \"quotes\", \\slashes, \\(interpolation), {prompt}, `literal` and \u{0000}.\n"
        let source = try missionSource(Data(prompt.utf8))
        XCTAssertEqual(source, try missionSource(Data(prompt.utf8)))
        XCTAssertTrue(source.contains(EmbedMissionGenerator.swiftString(prompt)))
        XCTAssertFalse(source.contains(prompt))
        let product = try metadata(["name": "Café 🏕️ \"quoted\" \\ name"])
        XCTAssertEqual(product.source, try metadata(["name": product.name]).source)
        XCTAssertTrue(product.source.contains(ProductMetadataGenerator.swiftString(product.name)))
        XCTAssertFalse(source.contains(#filePath))
        XCTAssertFalse(product.source.contains(#filePath))
    }

    func testUnchangedGenerationPreservesFileAndChangedGenerationReplacesIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writers: [(String, (String, URL) throws -> Void)] = [
            ("mission", EmbedMissionGenerator.writeGenerated),
            ("metadata", ProductMetadataGenerator.writeGenerated)
        ]
        for (name, write) in writers {
            let output = root.appendingPathComponent("\(name)/Embedded.swift")
            try write("first", output)
            let oldDate = Date(timeIntervalSince1970: 1000)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: output.path)
            try write("first", output)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: output.path)[.modificationDate] as? Date, oldDate)
            try write("second", output)
            XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "second")
            XCTAssertNotEqual(try FileManager.default.attributesOfItem(atPath: output.path)[.modificationDate] as? Date, oldDate)
        }
    }
}
