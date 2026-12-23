import Foundation
import XCTest

final class WorkflowPinningTests: XCTestCase {
    func testGitHubWorkflowsPinExternalActionsToCommitSHAs() throws {
        let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let workflowsDirectory = packageRoot.appendingPathComponent(".github/workflows")
        let files = try FileManager.default.contentsOfDirectory(
            at: workflowsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ).filter { ["yml", "yaml"].contains($0.pathExtension.lowercased()) }.sorted {
            $0.lastPathComponent < $1.lastPathComponent
        }

        let fileNames = Set(files.map(\.lastPathComponent))
        XCTAssertTrue(fileNames.contains("test.yml"))
        XCTAssertTrue(fileNames.contains("binary-release.yml"))
        XCTAssertTrue(fileNames.contains("release.yml"))

        var externalCounts: [String: Int] = [:]
        for file in files {
            let content = try String(contentsOf: file, encoding: .utf8)
            let references = Self.extractUsesReferences(from: content)
            for reference in references {
                if reference.hasPrefix("./") { continue }
                externalCounts[file.lastPathComponent, default: 0] += 1
                XCTAssertTrue(
                    Self.isPinnedActionReference(reference),
                    "\(file.lastPathComponent) uses unpinned action reference: \(reference)")
            }
        }
        XCTAssertGreaterThan(externalCounts["test.yml", default: 0], 0)
        XCTAssertGreaterThan(externalCounts["binary-release.yml", default: 0], 0)
    }

    func testPinnedActionReferenceValidation() {
        XCTAssertTrue(Self.isPinnedActionReference("actions/checkout@11d5960a326750d5838078e36cf38b85af677262"))
        XCTAssertTrue(Self.isPinnedActionReference("owner/repo/sub/path@ea165f8d65b6e75b540449e92b4886f43607fa02"))
        XCTAssertTrue(
            Self.isPinnedActionReference(
                "docker://ghcr.io/example/image@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"))

        XCTAssertFalse(Self.isPinnedActionReference("actions/checkout@v4"))
        XCTAssertFalse(Self.isPinnedActionReference("actions/checkout@v4.4.0"))
        XCTAssertFalse(Self.isPinnedActionReference("actions/checkout@main"))
        XCTAssertFalse(Self.isPinnedActionReference("actions/checkout@11d5960"))
        XCTAssertFalse(Self.isPinnedActionReference("actions/checkout@11D5960A326750D5838078E36CF38B85AF677262"))
        XCTAssertFalse(Self.isPinnedActionReference("docker://alpine:3.20"))
    }

    private static func extractUsesReferences(from yaml: String) -> [String] {
        var references: [String] = []
        var blockIndent: Int?
        for rawLine in yaml.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indent = line.prefix(while: { $0 == " " }).count
            if let activeBlockIndent = blockIndent {
                if indent > activeBlockIndent { continue }
                blockIndent = nil
            }
            if isBlockScalarHeader(trimmed) {
                blockIndent = indent
                continue
            }
            let normalized =
                trimmed.hasPrefix("- ") ? String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces) : trimmed
            guard normalized.hasPrefix("uses:") else { continue }
            var value = String(normalized.dropFirst("uses:".count))
            if let commentStart = value.firstIndex(of: "#") { value = String(value[..<commentStart]) }
            value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
            }
            if !value.isEmpty { references.append(value) }
        }
        return references
    }

    private static func isBlockScalarHeader(_ trimmed: String) -> Bool {
        guard let colon = trimmed.firstIndex(of: ":") else { return false }
        var rest = String(trimmed[trimmed.index(after: colon)...])
        if let commentStart = rest.firstIndex(of: "#") { rest = String(rest[..<commentStart]) }
        let indicator = rest.trimmingCharacters(in: .whitespaces)
        return ["|", "|-", "|+", ">", ">-", ">+"].contains(indicator)
    }

    private static func isPinnedActionReference(_ reference: String) -> Bool {
        if reference.hasPrefix("docker://") {
            let parts = reference.split(separator: "@", maxSplits: 1)
            guard parts.count == 2, parts[1].hasPrefix("sha256:") else { return false }
            let digest = parts[1].dropFirst("sha256:".count)
            return digest.count == 64 && digest.allSatisfy(isLowercaseHex)
        }
        let parts = reference.split(separator: "@", maxSplits: 1)
        guard parts.count == 2 else { return false }
        let target = parts[0]
        let ref = parts[1]
        guard target.split(separator: "/").count >= 2 else { return false }
        return ref.count == 40 && ref.allSatisfy(isLowercaseHex)
    }

    private static func isLowercaseHex(_ character: Character) -> Bool {
        ("0"..."9").contains(character) || ("a"..."f").contains(character)
    }
}
