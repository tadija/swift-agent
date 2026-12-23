import Foundation
import XCTest

final class VerifyScriptTests: XCTestCase {
    private static var packageRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private static var scriptURL: URL { packageRoot.appendingPathComponent("Scripts/verify.sh") }

    func testVerifyScriptExistsIsExecutableAndHasValidShellSyntax() throws {
        let path = Self.scriptURL.path
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "Scripts/verify.sh must exist")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: path), "Scripts/verify.sh must be executable")

        let syntax = try runProcess(executable: "/bin/sh", arguments: ["-n", path])
        XCTAssertEqual(syntax.exitCode, 0, "POSIX sh syntax check failed: \(syntax.stderr)")
    }

    func testVerifyScriptHelpAndDryRunModes() throws {
        let help = try runVerify(["--help"])
        XCTAssertEqual(help.exitCode, 0, help.stderr)
        XCTAssertTrue(help.stdout.contains("--quick"))
        XCTAssertTrue(help.stdout.contains("--full"))
        XCTAssertTrue(help.stdout.contains("--dry-run"))

        let quick = try runVerify(["--quick", "--dry-run"])
        XCTAssertEqual(quick.exitCode, 0, quick.stderr)
        XCTAssertTrue(quick.stdout.contains("swift format lint --strict --recursive Package.swift Sources Tests Plugins"))
        XCTAssertTrue(quick.stdout.contains("SWIFT_AGENT_INTEGRATION_TESTS=0 swift test --parallel --num-workers 4"))
        XCTAssertFalse(quick.stdout.contains("docc convert"))
        XCTAssertFalse(quick.stdout.contains("Tests/Integration/"))

        let ciDefault = try runVerify(["--dry-run"])
        XCTAssertEqual(ciDefault.exitCode, 0, ciDefault.stderr)
        XCTAssertTrue(ciDefault.stdout.contains("swift format lint --strict --recursive Package.swift Sources Tests Plugins"))
        XCTAssertTrue(ciDefault.stdout.contains("swift package dump-symbol-graph"))
        XCTAssertTrue(ciDefault.stdout.contains("docc convert Sources/SwiftAgentKit/SwiftAgentKit.docc"))
        XCTAssertTrue(ciDefault.stdout.contains("--warnings-as-errors"))
        XCTAssertTrue(ciDefault.stdout.contains("SWIFT_AGENT_INTEGRATION_TESTS=0 swift test --parallel --num-workers 4"))
        XCTAssertTrue(ciDefault.stdout.contains("swift build --product swag"))
        XCTAssertFalse(ciDefault.stdout.contains("swift build -c release --product swag"))
        XCTAssertTrue(ciDefault.stdout.contains("Tests/Integration/generic-cli-smoke.sh"))
        XCTAssertTrue(ciDefault.stdout.contains("Tests/Integration/scaffolding-smoke.sh"))
        XCTAssertFalse(ciDefault.stdout.contains("Tests/Integration/source-update-smoke.sh"))

        let full = try runVerify(["--full", "--dry-run", "--workers", "2", "--xunit-output", "timings.xml"])
        XCTAssertEqual(full.exitCode, 0, full.stderr)
        XCTAssertTrue(full.stdout.contains("SWIFT_AGENT_INTEGRATION_TESTS=1 swift test --parallel --num-workers 2"))
        XCTAssertTrue(full.stdout.contains("--xunit-output"))
        XCTAssertTrue(full.stdout.contains("timings.xml"))
        XCTAssertTrue(full.stdout.contains("swift build -c release --product swag"))
        XCTAssertTrue(full.stdout.contains("Tests/Integration/build-tool-smoke.sh"))
        XCTAssertTrue(full.stdout.contains("Tests/Integration/build-stamp-smoke.sh"))
        XCTAssertTrue(full.stdout.contains("Tests/Integration/package-consumer-smoke.sh"))
        XCTAssertTrue(full.stdout.contains("Tests/Integration/source-update-smoke.sh"))
    }

    func testVerifyScriptRejectsInvalidArguments() throws {
        let conflicting = try runVerify(["--quick", "--full", "--dry-run"])
        XCTAssertNotEqual(conflicting.exitCode, 0)
        XCTAssertTrue(conflicting.stderr.contains("conflicting mode flags"))

        let unknown = try runVerify(["--unknown-flag"])
        XCTAssertNotEqual(unknown.exitCode, 0)
        XCTAssertTrue(unknown.stderr.contains("unknown argument"))

        let badWorkers = try runVerify(["--workers", "0", "--dry-run"])
        XCTAssertNotEqual(badWorkers.exitCode, 0)
        XCTAssertTrue(badWorkers.stderr.contains("--workers"))

        let nonNumericWorkers = try runVerify(["--workers=abc", "--dry-run"])
        XCTAssertNotEqual(nonNumericWorkers.exitCode, 0)
        XCTAssertTrue(nonNumericWorkers.stderr.contains("--workers"))

        let missingValue = try runVerify(["--xunit-output"])
        XCTAssertNotEqual(missingValue.exitCode, 0)
        XCTAssertTrue(missingValue.stderr.contains("--xunit-output"))

        let emptyXUnit = try runVerify(["--xunit-output="])
        XCTAssertNotEqual(emptyXUnit.exitCode, 0)
        XCTAssertTrue(emptyXUnit.stderr.contains("--xunit-output"))
    }

    func testVerifyScriptWorksFromSubdirectory() throws {
        let docsDir = Self.packageRoot.appendingPathComponent("Docs")
        let result = try runProcess(
            executable: "/bin/sh", arguments: ["../Scripts/verify.sh", "--quick", "--dry-run", "--xunit-output", "out.xml"],
            workingDirectory: docsDir)
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        let expectedPath = docsDir.appendingPathComponent("out.xml").path
        XCTAssertTrue(result.stdout.contains("--xunit-output \(expectedPath)"))
    }

    func testVerifyScriptMirrorsCIWorkflowSmokeSuitesAndDocsReferenceIt() throws {
        let workflowText = try String(
            contentsOf: Self.packageRoot.appendingPathComponent(".github/workflows/test.yml"), encoding: .utf8)
        let ciScripts = Self.extractIntegrationScripts(from: workflowText)
        XCTAssertEqual(ciScripts.count, 11, "Expected 11 integration smoke scripts in .github/workflows/test.yml")

        let fullDryRun = try runVerify(["--full", "--dry-run"])
        XCTAssertEqual(fullDryRun.exitCode, 0, fullDryRun.stderr)
        let verifyScripts = Self.extractIntegrationScripts(from: fullDryRun.stdout)
        XCTAssertEqual(
            verifyScripts, ciScripts,
            "Scripts/verify.sh --full must run the exact same integration smoke suites as .github/workflows/test.yml")

        let onboarding = try String(contentsOf: Self.packageRoot.appendingPathComponent("Docs/Onboarding.md"), encoding: .utf8)
        XCTAssertTrue(onboarding.contains("Scripts/verify.sh --quick"))
        XCTAssertTrue(onboarding.contains("Scripts/verify.sh --full"))

        let testsDoc = try String(contentsOf: Self.packageRoot.appendingPathComponent("Docs/Tests.md"), encoding: .utf8)
        XCTAssertTrue(testsDoc.contains("Scripts/verify.sh --quick"))
        XCTAssertTrue(testsDoc.contains("Scripts/verify.sh --full"))
    }

    private func runVerify(_ arguments: [String]) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        try runProcess(executable: "/bin/sh", arguments: [Self.scriptURL.path] + arguments)
    }

    private func runProcess(
        executable: String, arguments: [String], workingDirectory: URL? = nil
    ) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory ?? Self.packageRoot

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return (
            exitCode: process.terminationStatus, stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self)
        )
    }

    private static func extractIntegrationScripts(from text: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: #"Tests/Integration/[A-Za-z0-9._-]+"#)
        let ns = text as NSString
        var seen: Set<String> = []
        var ordered: [String] = []
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            let value = ns.substring(with: match.range)
            if seen.insert(value).inserted { ordered.append(value) }
        }
        return ordered
    }
}
