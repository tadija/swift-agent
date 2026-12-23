import Foundation
import XCTest
@testable import SwiftAgentKit

final class DocumentationTests: XCTestCase {
    private static var packageRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    func testDocCCatalogLinksAndTopicCoverage() throws {
        let sourcesRoot = Self.packageRoot.appendingPathComponent("Sources/SwiftAgentKit")
        let doccRoot = sourcesRoot.appendingPathComponent("SwiftAgentKit.docc")

        let index = try Self.indexPublicAPI(under: sourcesRoot)
        XCTAssertTrue(index.topLevelTypes.contains("Configuration"))
        XCTAssertTrue(index.topLevelTypes.contains("WorkspaceConfigRisk"))
        XCTAssertTrue(index.topLevelTypes.contains("FlowCheckpoint"))
        XCTAssertTrue(index.topLevelTypes.contains("FlowStageCheckpoint"))
        XCTAssertTrue(index.topLevelTypes.contains("FlowSession"))
        XCTAssertFalse(index.topLevelTypes.contains("ModesConfiguration"))

        let docFiles = try FileManager.default.contentsOfDirectory(
            at: doccRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ).filter { $0.pathExtension == "md" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertFalse(docFiles.isEmpty)

        let articleNames = Set(docFiles.map { $0.deletingPathExtension().lastPathComponent })

        for file in docFiles {
            let content = try String(contentsOf: file, encoding: .utf8)
            for article in Self.extractDocArticleLinks(from: content) {
                XCTAssertTrue(
                    articleNames.contains(article), "\(file.lastPathComponent) references missing DocC article <doc:\(article)>"
                )
            }
            for symbol in Self.extractSymbolLinks(from: content) {
                XCTAssertTrue(
                    index.contains(symbolLink: symbol),
                    "\(file.lastPathComponent) references unresolved DocC symbol ``\(symbol)``")
            }
        }

        let landingURL = doccRoot.appendingPathComponent("SwiftAgentKit.md")
        let landingContent = try String(contentsOf: landingURL, encoding: .utf8)
        let curatedSymbols = Self.extractTopicListSymbols(from: landingContent)
        XCTAssertEqual(curatedSymbols.count, Set(curatedSymbols).count, "SwiftAgentKit.md contains duplicate topic entries")

        let curatedSet = Set(curatedSymbols)
        let missingTypes = index.topLevelTypes.subtracting(curatedSet).sorted()
        XCTAssertEqual(missingTypes, [], "SwiftAgentKit.md is missing public top-level types from Topics")
    }

    func testDocCParserRejectsStaleLinks() throws {
        let sourcesRoot = Self.packageRoot.appendingPathComponent("Sources/SwiftAgentKit")
        let index = try Self.indexPublicAPI(under: sourcesRoot)
        XCTAssertFalse(index.contains(symbolLink: "ModesConfiguration"))
        XCTAssertFalse(index.contains(symbolLink: "Configuration/load(workspace:agent:userDirectory:)"))
        XCTAssertTrue(
            index.contains(
                symbolLink:
                    "Configuration/load(workspace:agent:userDirectory:includeWorkspaceConfig:requireTrustedWorkspaceConfig:)"))
        XCTAssertTrue(index.contains(symbolLink: "Runner/start(_:harnesses:reviewer:onOutput:)"))
        XCTAssertTrue(index.contains(symbolLink: "Runner/startFlow(_:harnesses:reviewer:onStageStart:onOutput:)"))
        XCTAssertTrue(
            index.contains(
                symbolLink: "Runner/execute(_:harnesses:reviewer:onEvent:onHarnessesSelected:onProgress:onOutput:onIteration:)")
        )
        XCTAssertTrue(index.contains(symbolLink: "Runner/pullRequestProvider"))
        XCTAssertTrue(index.contains(symbolLink: "RunSession/cancel()"))
        XCTAssertTrue(index.contains(symbolLink: "FlowSession/cancel()"))
        XCTAssertTrue(index.contains(symbolLink: "TemplateCatalog/init(overrides:)"))
    }

    func testDocsAndProjectTemplateHaveNoStaleTasksModeReferences() throws {
        let apiDoc = try String(contentsOf: Self.packageRoot.appendingPathComponent("Docs/API.md"), encoding: .utf8)
        XCTAssertFalse(apiDoc.contains("workspace.mode = .tasks"))
        XCTAssertFalse(apiDoc.contains("AgentDefinition.mode` or generated"))
        XCTAssertFalse(apiDoc.contains("Exhaustive mode switches must add `.tasks`"))
        XCTAssertTrue(apiDoc.contains("configuration.tasks.enabled = true"))

        let buildToolingDoc = try String(
            contentsOf: Self.packageRoot.appendingPathComponent("Docs/BuildTooling.md"), encoding: .utf8)
        XCTAssertFalse(buildToolingDoc.contains("Tasks mode is supported by product metadata"))
        XCTAssertTrue(buildToolingDoc.contains("tasks: product.tasks ?? false"))

        let templateFile = try String(
            contentsOf: Self.packageRoot.appendingPathComponent("Sources/SwiftAgentKit/Templates/Projects/readme.md"),
            encoding: .utf8)
        XCTAssertFalse(templateFile.contains("--mode tasks"))
        XCTAssertTrue(templateFile.contains("`--tasks`"))

        let bundledReadme = try TemplateCatalog.bundled.template("projects.readme")
        XCTAssertFalse(bundledReadme.contains("--mode tasks"))
        XCTAssertTrue(bundledReadme.contains("`--tasks`"))
    }

    private struct PublicAPIIndex {
        let topLevelTypes: Set<String>
        let membersByType: [String: Set<String>]

        func contains(symbolLink raw: String) -> Bool {
            var normalized = raw
            if normalized == "SwiftAgentKit" { return true }
            if normalized.hasPrefix("SwiftAgentKit/") { normalized = String(normalized.dropFirst("SwiftAgentKit/".count)) }
            let components = normalized.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if components.count == 1 { return topLevelTypes.contains(components[0]) }
            guard components.count == 2 else { return false }
            let typeName = components[0]
            let member = components[1]
            guard topLevelTypes.contains(typeName) else { return false }
            return membersByType[typeName]?.contains(member) ?? false
        }
    }

    private static func indexPublicAPI(under root: URL) throws -> PublicAPIIndex {
        var topLevelTypes: Set<String> = []
        var membersByType: [String: Set<String>] = [:]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            throw AgentError.message("Cannot enumerate \(root.path)")
        }
        for case let file as URL in enumerator where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            parsePublicDeclarations(from: source, topLevelTypes: &topLevelTypes, membersByType: &membersByType)
        }
        return PublicAPIIndex(topLevelTypes: topLevelTypes, membersByType: membersByType)
    }

    private static func parsePublicDeclarations(
        from source: String, topLevelTypes: inout Set<String>, membersByType: inout [String: Set<String>]
    ) {
        let stripped = stripCommentsAndStrings(source)
        let bytes = Array(stripped.utf8)
        var braceDepth = 0
        var activeType: (name: String, depth: Int, isPublicExtension: Bool)?

        func skipWhitespace(_ cursor: inout Int) {
            while cursor < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[cursor]) { cursor += 1 }
        }

        func readIdentifier(_ cursor: inout Int) -> String? {
            skipWhitespace(&cursor)
            let start = cursor
            while cursor < bytes.count {
                let b = bytes[cursor]
                let isAlphaNum = (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x5F
                if !isAlphaNum { break }
                cursor += 1
            }
            guard cursor > start else { return nil }
            return String(decoding: bytes[start..<cursor], as: UTF8.self)
        }

        func readBalancedParentheses(_ cursor: inout Int) -> String? {
            skipWhitespace(&cursor)
            guard cursor < bytes.count, bytes[cursor] == 0x28 else { return nil }  // '('
            cursor += 1
            let start = cursor
            var depth = 1
            while cursor < bytes.count, depth > 0 {
                if bytes[cursor] == 0x28 { depth += 1 } else if bytes[cursor] == 0x29 { depth -= 1 }
                if depth > 0 { cursor += 1 }
            }
            let content = String(decoding: bytes[start..<cursor], as: UTF8.self)
            if cursor < bytes.count { cursor += 1 }
            return content
        }

        let lines = stripped.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var lineOffsets: [Int] = []
        var offset = 0
        for line in lines {
            lineOffsets.append(offset)
            offset += line.utf8.count + 1
        }

        for (lineIndex, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let lineStartDepth = braceDepth

            if let active = activeType, lineStartDepth < active.depth { activeType = nil }

            if lineStartDepth == 0 {
                if let match = matchFirst(
                    in: trimmed,
                    pattern:
                        #"^public\s+(?:final\s+|indirect\s+)?(?:struct|class|enum|protocol|actor|typealias)\s+([A-Za-z_][A-Za-z0-9_]*)"#
                ) {
                    topLevelTypes.insert(match)
                    if trimmed.contains("{") { activeType = (name: match, depth: 1, isPublicExtension: false) }
                } else if let match = matchFirst(
                    in: trimmed, pattern: #"^(public\s+)?extension\s+([A-Za-z_][A-Za-z0-9_]*)"#, group: 2)
                {
                    let isPublic = trimmed.hasPrefix("public ")
                    if trimmed.contains("{") { activeType = (name: match, depth: 1, isPublicExtension: isPublic) }
                }
            } else if let active = activeType, lineStartDepth == active.depth {
                let isPublicMember =
                    trimmed.hasPrefix("public ")
                    || (active.isPublicExtension && !trimmed.hasPrefix("private ") && !trimmed.hasPrefix("fileprivate ")
                        && !trimmed.hasPrefix("internal "))
                if isPublicMember {
                    if let nested = matchFirst(
                        in: trimmed,
                        pattern:
                            #"^(?:public\s+)?(?:final\s+|indirect\s+)?(?:struct|class|enum|protocol|actor|typealias)\s+([A-Za-z_][A-Za-z0-9_]*)"#
                    ) {
                        membersByType[active.name, default: []].insert(nested)
                    } else if let prop = matchFirst(
                        in: trimmed,
                        pattern:
                            #"^(?:public\s+)?(?:(?:static|class|nonisolated|nonisolated\(unsafe\)|mutating)\s+)*(?:var|let)\s+([A-Za-z_][A-Za-z0-9_]*)"#
                    ) {
                        membersByType[active.name, default: []].insert(prop)
                    } else if trimmed.range(
                        of:
                            #"^(?:public\s+)?(?:(?:static|class|mutating|nonisolated|convenience|required|override)\s+)*(?:func|init)\b"#,
                        options: .regularExpression) != nil
                    {
                        var cursor = lineOffsets[lineIndex]
                        var isInit = false
                        var funcName: String?
                        while let token = readIdentifier(&cursor) {
                            if token == "init" {
                                isInit = true
                                funcName = "init"
                                break
                            }
                            if token == "func" {
                                funcName = readIdentifier(&cursor)
                                break
                            }
                            if ["public", "static", "class", "mutating", "nonisolated", "convenience", "required", "override"]
                                .contains(token)
                            {
                                continue
                            }
                            break
                        }
                        if let name = funcName {
                            if isInit, cursor < bytes.count, bytes[cursor] == 0x3F || bytes[cursor] == 0x21 {
                                cursor += 1  // failable init? / init!
                            }
                            // Skip optional generic clause <...>
                            skipWhitespace(&cursor)
                            if cursor < bytes.count, bytes[cursor] == 0x3C {
                                var angleDepth = 1
                                cursor += 1
                                while cursor < bytes.count, angleDepth > 0 {
                                    if bytes[cursor] == 0x3C {
                                        angleDepth += 1
                                    } else if bytes[cursor] == 0x3E {
                                        angleDepth -= 1
                                    }
                                    cursor += 1
                                }
                            }
                            if let rawParams = readBalancedParentheses(&cursor) {
                                let labels = extractParameterLabels(from: rawParams)
                                let signature = "\(name)(\(labels.map { $0 + ":" }.joined()))"
                                membersByType[active.name, default: []].insert(signature)
                            }
                        }
                    }
                }
            }

            for byte in line.utf8 {
                if byte == 0x7B {  // '{'
                    braceDepth += 1
                } else if byte == 0x7D {  // '}'
                    braceDepth = max(0, braceDepth - 1)
                }
            }
            if let active = activeType, braceDepth < active.depth { activeType = nil }
        }
    }

    private static func extractParameterLabels(from parameterList: String) -> [String] {
        let trimmed = parameterList.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        var parts: [String] = []
        var current = ""
        var parenDepth = 0
        var bracketDepth = 0
        var angleDepth = 0
        var braceDepth = 0
        for character in trimmed {
            switch character {
            case "(": parenDepth += 1
            case ")": parenDepth = max(0, parenDepth - 1)
            case "[": bracketDepth += 1
            case "]": bracketDepth = max(0, bracketDepth - 1)
            case "<": angleDepth += 1
            case ">": angleDepth = max(0, angleDepth - 1)
            case "{": braceDepth += 1
            case "}": braceDepth = max(0, braceDepth - 1)
            case "," where parenDepth == 0 && bracketDepth == 0 && angleDepth == 0 && braceDepth == 0:
                parts.append(current)
                current = ""
                continue
            default: break
            }
            current.append(character)
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(current) }

        return parts.compactMap { param in
            guard let colon = param.firstIndex(of: ":") else { return nil }
            let header = param[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
            return header.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
        }
    }

    private static func stripCommentsAndStrings(_ source: String) -> String {
        let bytes = Array(source.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x2F, i + 1 < bytes.count, bytes[i + 1] == 0x2F {  // //
                i += 2
                while i < bytes.count, bytes[i] != 0x0A { i += 1 }
            } else if bytes[i] == 0x2F, i + 1 < bytes.count, bytes[i + 1] == 0x2A {  // /*
                i += 2
                var depth = 1
                while i + 1 < bytes.count, depth > 0 {
                    if bytes[i] == 0x2F, bytes[i + 1] == 0x2A {
                        depth += 1
                        i += 2
                    } else if bytes[i] == 0x2A, bytes[i + 1] == 0x2F {
                        depth -= 1
                        i += 2
                    } else {
                        if bytes[i] == 0x0A { output.append(0x0A) }
                        i += 1
                    }
                }
            } else if bytes[i] == 0x23 {  // raw string literal #"..."# or #"""..."""#
                let start = i
                var hashes = 0
                while i < bytes.count, bytes[i] == 0x23 {
                    hashes += 1
                    i += 1
                }
                if i + 2 < bytes.count, bytes[i] == 0x22, bytes[i + 1] == 0x22, bytes[i + 2] == 0x22 {
                    i += 3
                    while i + 2 + hashes < bytes.count {
                        if bytes[i] == 0x22, bytes[i + 1] == 0x22, bytes[i + 2] == 0x22,
                            (0..<hashes).allSatisfy({ bytes[i + 3 + $0] == 0x23 })
                        {
                            i += 3 + hashes
                            break
                        }
                        if bytes[i] == 0x0A { output.append(0x0A) }
                        i += 1
                    }
                } else if i < bytes.count, bytes[i] == 0x22 {
                    i += 1
                    while i + hashes < bytes.count {
                        if bytes[i] == 0x22, (0..<hashes).allSatisfy({ bytes[i + 1 + $0] == 0x23 }) {
                            i += 1 + hashes
                            break
                        }
                        if bytes[i] == 0x0A { output.append(0x0A) }
                        i += 1
                    }
                } else {
                    for k in start..<i { output.append(bytes[k]) }
                }
            } else if bytes[i] == 0x22, i + 2 < bytes.count, bytes[i + 1] == 0x22, bytes[i + 2] == 0x22 {  // """
                i += 3
                while i + 2 < bytes.count {
                    if bytes[i] == 0x22, bytes[i + 1] == 0x22, bytes[i + 2] == 0x22 {
                        i += 3
                        break
                    }
                    if bytes[i] == 0x0A { output.append(0x0A) }
                    i += 1
                }
            } else if bytes[i] == 0x22 {  // "
                i += 1
                while i < bytes.count {
                    if bytes[i] == 0x5C {
                        i += 2
                        continue
                    }
                    if bytes[i] == 0x22 {
                        i += 1
                        break
                    }
                    if bytes[i] == 0x0A { output.append(0x0A) }
                    i += 1
                }
            } else {
                output.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func stripCodeFences(from markdown: String) -> String {
        var result: [String] = []
        var inFence = false
        for rawLine in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inFence.toggle()
                continue
            }
            if !inFence { result.append(String(rawLine)) }
        }
        return result.joined(separator: "\n")
    }

    private static func extractSymbolLinks(from markdown: String) -> [String] {
        let prose = stripCodeFences(from: markdown)
        let regex = try! NSRegularExpression(pattern: #"``([^`\n]+)``"#)
        let ns = prose as NSString
        return regex.matches(in: prose, range: NSRange(prose.startIndex..., in: prose)).map {
            ns.substring(with: $0.range(at: 1))
        }
    }

    private static func extractDocArticleLinks(from markdown: String) -> [String] {
        let prose = stripCodeFences(from: markdown)
        let regex = try! NSRegularExpression(pattern: #"<doc:([A-Za-z0-9_/-]+)>"#)
        let ns = prose as NSString
        return regex.matches(in: prose, range: NSRange(prose.startIndex..., in: prose)).map {
            ns.substring(with: $0.range(at: 1))
        }
    }

    private static func extractTopicListSymbols(from markdown: String) -> [String] {
        let prose = stripCodeFences(from: markdown)
        var symbols: [String] = []
        for rawLine in prose.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if let match = matchFirst(in: trimmed, pattern: #"^-\s+``([^`\n]+)``$"#) { symbols.append(match) }
        }
        return symbols
    }

    private static func matchFirst(in text: String, pattern: String, group: Int = 1) -> String? {
        let regex = try! NSRegularExpression(pattern: pattern)
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
            match.range(at: group).location != NSNotFound
        else { return nil }
        return (text as NSString).substring(with: match.range(at: group))
    }
}
