import XCTest
@testable import SwiftAgentKit

final class ConfigurationTests: XCTestCase {
    func testTaskReportsDefaultsAndRoundTrip() throws {
        XCTAssertTrue(Configuration().tasks.reports)
        XCTAssertTrue(try JSONDecoder().decode(Configuration.self, from: Data("{}".utf8)).tasks.reports)
        let disabled = try JSONDecoder().decode(Configuration.self, from: Data(#"{"tasks":{"reports":false}}"#.utf8))
        XCTAssertFalse(disabled.tasks.reports)
        let roundTrip = try JSONDecoder().decode(Configuration.self, from: JSONEncoder().encode(disabled))
        XCTAssertFalse(roundTrip.tasks.reports)
    }

    func testRuntimeGitKeysRoundTrip() throws {
        let data = Data(#"{"git":{"identity":"git","branch":"improvements"}}"#.utf8)
        let configuration = try JSONDecoder().decode(Configuration.self, from: data)
        XCTAssertEqual(configuration.git.identity, "git")
        XCTAssertEqual(configuration.git.branch, "improvements")
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(configuration)) as? [String: Any])
        let git = try XCTUnwrap(encoded["git"] as? [String: Any])
        XCTAssertEqual(git["identity"] as? String, "git")
        XCTAssertEqual(git["branch"] as? String, "improvements")
    }

    func testModeDirectoriesRejectAmbiguousAndEscapingPaths() throws {
        for path in ["", ".", "./", "a/..", "/tmp", "a//b", "a/./b", "a/", ".GiT/objects", "a\0b"] {
            for mode in [ExecutionMode.io, .tasks] {
                var configuration = Configuration()
                configuration.mode = mode
                configuration.io.inputPath = path
                configuration.tasks.path = path
                XCTAssertThrowsError(try configuration.validate(), "Accepted \(mode): \(path)")
            }
        }
        for path in ["input", "assets/source", "source files"] {
            var configuration = Configuration()
            configuration.mode = .io
            configuration.io.inputPath = path
            XCTAssertNoThrow(try configuration.validate())
        }
    }

    func testLayeredDeliveryConfigurationAndApplicationDefaults() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fixture) }
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        let commands = CommandRunner()
        for args in [
            ["init", "-b", "main"],
            [
                "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m",
                "Initial",
            ],
        ] { XCTAssertEqual(try commands.run("/usr/bin/env", ["git"] + args, cwd: fixture).status, 0) }
        let agent = AgentDefinition(name: "Scout", executableName: "scout", delivery: .git, gitBranch: "example-agent")
        let repository = try Workspace(at: fixture)
        let defaults = try Configuration.load(workspace: repository, agent: agent)
        XCTAssertEqual(defaults.delivery, .git)
        XCTAssertEqual(defaults.git.action, .commit)
        XCTAssertNil(defaults.git.branch)
        XCTAssertEqual(defaults.effective(agent: agent).git.branch, "example-agent")
        let path = fixture.appendingPathComponent("scout.json")
        for (json, delivery, action) in [
            (#"{"delivery":"local","git":{"branch":"develop"}}"#, Delivery.local, GitAction.commit),
            (#"{"delivery":"git","git":{"action":"pr","branch":"develop"}}"#, .git, .pr),
            (#"{"git":{"action":"push","branch":"develop"}}"#, .git, .push),
        ] {
            try Data(json.utf8).write(to: path)
            let configuration = try Configuration.load(workspace: repository, agent: agent)
            XCTAssertEqual(configuration.delivery, delivery)
            XCTAssertEqual(configuration.git.action, action)
            XCTAssertEqual(configuration.git.branch, "develop")
            XCTAssertEqual(configuration.effective(agent: agent).git.branch, "develop")
        }
        for json in [#"{"delivery":"local"}"#, #"{"delivery":"git","git":{"action":"pr"}}"#] {
            try Data(json.utf8).write(to: path)
            XCTAssertNil(try Configuration.load(workspace: repository, agent: agent).effective(agent: agent).git.branch)
        }
        for json in [#"{"delivery":"branch"}"#, #"{"delivery":42}"#, #"{"git":{"branch":""}}"#, #"{"git":null}"#] {
            try Data(json.utf8).write(to: path)
            XCTAssertThrowsError(try Configuration.load(workspace: repository, agent: agent))
        }
    }

    func testLayeredDeepMergePreservesSiblingKeysAcrossNestedSections() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fixture) }
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        let userDir = fixture.appendingPathComponent("user-config")
        let workspaceDir = fixture.appendingPathComponent("repo")
        let executable = "deepmerge-" + UUID().uuidString.lowercased()
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)

        let agent = AgentDefinition(name: "DeepMerge", executableName: executable)
        try Data(
            #"{"git":{"identity":"Global <global@example.invalid>","branch":"global-branch"},"harness":{"name":"ollama","ollama":{"model":"qwen2.5-coder","host":"http://192.168.1.50:11434"}},"limits":{"maxIterations":5,"failureLimit":4}}"#
                .utf8
        ).write(to: userDir.appendingPathComponent("config.json"))
        try Data(
            #"{"git":{"action":"push"},"harness":{"ollama":{"host":"http://127.0.0.1:11434","maxTurns":25}},"limits":{"maxIterations":2}}"#
                .utf8
        ).write(to: workspaceDir.appendingPathComponent(executable + ".json"))

        let configuration = try Configuration.load(
            workspace: try Workspace(at: workspaceDir), agent: agent, userDirectory: userDir)
        XCTAssertEqual(configuration.git.identity, "Global <global@example.invalid>")
        XCTAssertEqual(configuration.git.branch, "global-branch")
        XCTAssertEqual(configuration.git.action, .push)
        XCTAssertEqual(configuration.harness.name, "ollama")
        XCTAssertEqual(configuration.harness.ollama.model, "qwen2.5-coder")
        XCTAssertEqual(configuration.harness.ollama.host, "http://127.0.0.1:11434")
        XCTAssertEqual(configuration.harness.ollama.maxTurns, 25)
        XCTAssertEqual(configuration.limits.maxIterations, 2)
        XCTAssertEqual(configuration.limits.failureLimit, 4)
    }

    func testConfigurationErrorsIdentifySourceAndUnknownSettings() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: fixture) }
        // A unique namespace keeps the fixture independent of user configuration.
        let agent = AgentDefinition(name: "Fixture", executableName: "fixture-" + UUID().uuidString)
        let path = fixture.appendingPathComponent(agent.executableName + ".json")
        let repository = try Workspace(at: fixture)
        for json in [
            #"{"delivery":"commit"}"#, #"{"delivery":"push"}"#, #"{"delivery":"pr"}"#, #"{"push":true}"#, #"{"push":false}"#,
            "[]", "{", #"{"limits":{"maxIterations":"three"}}"#, #"{"limits":{"maxIterations":0}}"#,
            #"{"verificaton":[],"maxIteration":3}"#, #"{"limits":{"maxIter":3}}"#,
            #"{"harness":{"ollama":{"hosts":"http://127.0.0.1:11434"}}}"#,
        ] {
            try Data(json.utf8).write(to: path)
            XCTAssertThrowsError(try Configuration.load(workspace: repository, agent: agent)) { error in
                XCTAssertTrue(String(describing: error).contains(path.path), "\(error)")
                if json.contains("verificaton") {
                    XCTAssertTrue(String(describing: error).contains("Unknown settings: maxIteration, verificaton"))
                }
                if json.contains("\"maxIter\"") {
                    XCTAssertTrue(String(describing: error).contains("Unknown settings: limits.maxIter"), "\(error)")
                }
                if json.contains("\"hosts\"") {
                    XCTAssertTrue(String(describing: error).contains("Unknown settings: harness.ollama.hosts"), "\(error)")
                }
            }
        }
    }

    func testDefaultEncodingIncludesAutomaticSettingsAsNull() throws {
        let data = try JSONEncoder().encode(Configuration(agent: .testAgent))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["prompt", "baseline", "verification", "inventorySkips"] {
            XCTAssertTrue(object[key] is NSNull, "Expected null default for \(key)")
        }
        let tasks = try XCTUnwrap(object["tasks"] as? [String: Any])
        XCTAssertEqual(tasks["reports"] as? Bool, true)
        let reviewer = try XCTUnwrap(object["reviewer"] as? [String: Any])
        XCTAssertTrue(reviewer["harness"] is NSNull)
        XCTAssertTrue(reviewer["command"] is NSNull)
        let mission = try XCTUnwrap(object["mission"] as? [String: Any])
        XCTAssertTrue(mission["name"] is NSNull)
        XCTAssertTrue(mission["completionCriteria"] is NSNull)
        let git = try XCTUnwrap(object["git"] as? [String: Any])
        XCTAssertTrue(git["branch"] is NSNull)
        XCTAssertTrue(git["base"] is NSNull)
        let harness = try XCTUnwrap(object["harness"] as? [String: Any])
        XCTAssertTrue(harness["name"] is NSNull)
        XCTAssertTrue(harness["rotation"] is NSNull)
        XCTAssertTrue(harness["customCommand"] is NSNull)
        let ollama = try XCTUnwrap(harness["ollama"] as? [String: Any])
        XCTAssertTrue(ollama["model"] is NSNull)
        let openai = try XCTUnwrap(harness["openai"] as? [String: Any])
        XCTAssertTrue(openai["model"] is NSNull)

        let decoded = try JSONDecoder().decode(Configuration.self, from: data)
        try decoded.validate()
        XCTAssertEqual(decoded.limits.maxIterations, 1)
        XCTAssertEqual(decoded.limits.failureLimit, 3)
        XCTAssertEqual(decoded.limits.saturationLimit, 2)
        XCTAssertEqual(decoded.instructions, "")
        XCTAssertEqual(decoded.protectedPaths, [])
        XCTAssertEqual(decoded.limits.timeoutSeconds, 1800)
        XCTAssertEqual(decoded.limits.maxChangedFiles, 12)
        XCTAssertEqual(decoded.limits.maxPatchBytes, 100_000)
        XCTAssertEqual(decoded.harness.ollama.host, "http://127.0.0.1:11434")
        XCTAssertEqual(decoded.harness.ollama.maxTurns, 40)
        XCTAssertEqual(decoded.harness.ollama.contextLength, 32768)
        XCTAssertEqual(decoded.harness.openai.baseURL, "https://api.openai.com/v1")
        XCTAssertEqual(decoded.harness.openai.apiKeyEnv, "OPENAI_API_KEY")
        XCTAssertEqual(decoded.git.identity, Configuration(agent: .testAgent).git.identity)
    }

    func testOllamaSettingsAcceptLANHostAndRejectInvalidValues() throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.harness.ollama.host = "http://192.168.1.50:11434"
        configuration.harness.ollama.model = "local-model:latest"
        XCTAssertNoThrow(try configuration.validate())
        for host in [
            "localhost:11434", "file:///tmp/ollama", "http://", "http://user:secret@localhost:11434",
            "http://localhost:11434?model=x",
        ] {
            configuration.harness.ollama.host = host
            XCTAssertThrowsError(try configuration.validate(), host)
        }
        configuration.harness.ollama.host = Configuration(agent: .testAgent).harness.ollama.host
        configuration.harness.ollama.maxTurns = 0
        XCTAssertThrowsError(try configuration.validate())
        configuration.harness.ollama.maxTurns = 40
        configuration.harness.ollama.contextLength = 0
        XCTAssertThrowsError(try configuration.validate())
    }

    func testTimeoutValidationRequiresFinitePositiveValueWithinOneDay() throws {
        XCTAssertThrowsError(
            try JSONDecoder().decode(Configuration.self, from: Data(#"{"limits":{"timeoutSeconds":true}}"#.utf8)))
        var emptyChecks = Configuration()
        emptyChecks.baseline = []
        emptyChecks.verification = []
        XCTAssertNoThrow(try emptyChecks.validate())
        emptyChecks.baseline = ["  "]
        XCTAssertThrowsError(try emptyChecks.validate())

        var configuration = Configuration(agent: .testAgent)
        for timeout in [Double.nan, .infinity, -.infinity, -1, 0, 86400.0.nextUp] {
            configuration.limits.timeoutSeconds = timeout
            XCTAssertThrowsError(try configuration.validate(), "Accepted timeout: \(timeout)")
        }
        for timeout in [0.001, 1800, 86400] {
            configuration.limits.timeoutSeconds = timeout
            XCTAssertNoThrow(try configuration.validate(), "Rejected timeout: \(timeout)")
        }
    }

    func testMaxPatchBytesInventorySkipsAndEcosystemVerificationHints() throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.limits.maxPatchBytes = 999
        XCTAssertThrowsError(try configuration.validate())
        configuration.limits.maxPatchBytes = 250_000
        configuration.inventorySkips = ["DerivedData", "vendor/*"]
        XCTAssertNoThrow(try configuration.validate())
        configuration.inventorySkips = [" "]
        XCTAssertThrowsError(try configuration.validate())

        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        try Data("[package]\nname = \"demo\"\n".utf8).write(to: fixture.appendingPathComponent("Cargo.toml"))
        let hint = try XCTUnwrap(Configuration(agent: .testAgent).missingVerificationMessage(at: fixture, agent: .testAgent))
        XCTAssertTrue(hint.contains("No verification configured."))
        XCTAssertTrue(hint.contains("Detected Cargo.toml; consider `cargo test`."))
        XCTAssertTrue(Configuration(agent: .testAgent).verificationCommands(at: fixture).isEmpty)

        let autoRust = try Configuration.preset("auto", at: fixture, agent: .testAgent)
        XCTAssertEqual(autoRust.verification, ["cargo test"])
        XCTAssertEqual(autoRust.inventorySkips, ["target"])
        let python = try Configuration.preset("python", at: fixture, agent: .testAgent)
        XCTAssertEqual(python.verification, ["pytest"])
        XCTAssertEqual(python.inventorySkips, [".venv", "venv", "__pycache__", ".pytest_cache"])
        XCTAssertThrowsError(try Configuration.preset("cobol", at: fixture, agent: .testAgent))
    }
}
