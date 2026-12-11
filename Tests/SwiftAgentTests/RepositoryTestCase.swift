import XCTest
@testable import SwiftAgentKit

func assertThrowsAsync<T>(
    _ expression: () async throws -> T, _ message: String = "", file: StaticString = #filePath, line: UInt = #line,
    verify: (Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("Expected error" + (message.isEmpty ? "" : ": \(message)"), file: file, line: line)
    } catch { verify(error) }
}

func assertNoThrowAsync<T>(
    _ expression: () async throws -> T, _ message: String = "", file: StaticString = #filePath, line: UInt = #line
) async {
    do { _ = try await expression() } catch {
        XCTFail("Unexpected error\(message.isEmpty ? "" : " (\(message))"): \(error)", file: file, line: line)
    }
}

struct FakeHarness: HarnessAdapter, @unchecked Sendable {
    let name = "fake"
    var action: (URL) throws -> CommandResult
    func detect(in directory: URL) async throws {}
    func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult { try action(cwd) }
}

class RepositoryTestCase: XCTestCase {
    override func invokeTest() { ExecutionContext.$isRequested.withValue({ CLISignals.requested != 0 }) { super.invokeTest() } }
    var temporary: URL!
    var checkout: URL!
    var data: URL!
    let commands = CommandRunner()

    override func setUpWithError() throws {
        CLISignals.requested = 0
        temporary = FileManager.default.temporaryDirectory.appendingPathComponent("swag-tests-" + UUID().uuidString)
        checkout = temporary.appendingPathComponent("project")
        data = temporary.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        try git(["init", "-b", "main"])
        try git(["config", "user.name", "SwiftAgent Test"])
        try git(["config", "user.email", "test@example.invalid"])
        try write("value.txt", "before\n")
        try write("swag.json", "{\"verification\":[\"test -s value.txt\"]}")
        try git(["add", "."])
        try git(["commit", "-m", "Initial"])
    }
    override func tearDownWithError() throws {
        CLISignals.requested = 0
        if let temporary { try? FileManager.default.removeItem(at: temporary) }
    }
    func write(_ path: String, _ content: String, at root: URL? = nil) throws {
        try Data(content.utf8).write(to: (root ?? checkout).appendingPathComponent(path))
    }
    @discardableResult func git(_ arguments: [String], at root: URL? = nil) throws -> String {
        let result = try commands.run("/usr/bin/env", ["git"] + arguments, cwd: root ?? checkout, cancellable: false)
        guard result.status == 0 else { throw AgentError.message(result.output) }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func run(_ action: @escaping (URL) throws -> CommandResult) async throws -> Record {
        try await ExecutionContext.$isRequested.withValue({ CLISignals.requested != 0 }) {
            try await Runner(agent: .testAgent).run(at: checkout, harness: FakeHarness(action: action), dataDirectory: data)
        }
    }
    func withCLISignals<T>(_ body: () async throws -> T) async throws -> T {
        try await ExecutionContext.$isRequested.withValue({ CLISignals.requested != 0 }) { try await body() }
    }
    func success() -> CommandResult { CommandResult(status: 0, output: "Correct the value fixture", timedOut: false) }
    func assertNoCommit() throws {
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "1")
        XCTAssertFalse(try git(["branch", "--list"]).contains("swag/"))
        XCTAssertEqual(try git(["worktree", "list", "--porcelain"]).components(separatedBy: "worktree ").count, 2)
    }
}

extension AgentDefinition {
    static let testAgent = AgentDefinition(
        name: "Swift Agent", executableName: "swag", mission: "Improve one fixture with a verified change.", delivery: .git,
        gitBranch: "swag/project")
}
