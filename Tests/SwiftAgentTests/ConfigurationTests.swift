import XCTest
@testable import SwiftAgentKit

final class ConfigurationTests: XCTestCase {
    func testTaskReportsDefaultsAndRoundTrip() throws {
        XCTAssertTrue(Configuration().taskReports)
        XCTAssertTrue(try JSONDecoder().decode(Configuration.self, from: Data("{}".utf8)).taskReports)
        let disabled = try JSONDecoder().decode(Configuration.self, from: Data(#"{"taskReports":false}"#.utf8))
        XCTAssertFalse(disabled.taskReports)
        let roundTrip = try JSONDecoder().decode(Configuration.self, from: JSONEncoder().encode(disabled))
        XCTAssertFalse(roundTrip.taskReports)
    }

    func testRuntimeGitKeysRoundTripAndRejectOldNames() throws {
        let data = Data(#"{"gitIdentity":"git","gitBranch":"improvements"}"#.utf8)
        let configuration = try JSONDecoder().decode(Configuration.self, from: data)
        XCTAssertEqual(configuration.gitIdentity, "git")
        XCTAssertEqual(configuration.gitBranch, "improvements")
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(configuration)) as? [String: Any])
        XCTAssertEqual(encoded["gitIdentity"] as? String, "git")
        XCTAssertEqual(encoded["gitBranch"] as? String, "improvements")
        XCTAssertNil(encoded["commitIdentity"])
        XCTAssertNil(encoded["branch"])
        for json in [#"{"commitIdentity":"git"}"#, #"{"branch":"main"}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(Configuration.self, from: Data(json.utf8)))
        }
    }

    func testModeDirectoriesRejectAmbiguousAndEscapingPaths() throws {
        for path in ["", ".", "./", "a/..", "/tmp", "a//b", "a/./b", "a/", ".GiT/objects", "a\0b"] {
            for mode in [ExecutionMode.io, .tasks] {
                var configuration = Configuration()
                configuration.mode = mode
                configuration.inputPath = path
                configuration.tasksPath = path
                XCTAssertThrowsError(try configuration.validate(), "Accepted \(mode): \(path)")
            }
        }
        for path in ["input", "assets/source", "source files"] {
            var configuration = Configuration()
            configuration.mode = .io
            configuration.inputPath = path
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
        let agent = AgentDefinition(name: "Scout", executableName: "scout", defaultDelivery: .git, defaultBranch: "example-agent")
        let repository = try Workspace(at: fixture)
        let defaults = try Configuration.load(workspace: repository, agent: agent)
        XCTAssertEqual(defaults.delivery, .git)
        XCTAssertEqual(defaults.gitAction, .commit)
        XCTAssertNil(defaults.gitBranch)
        XCTAssertEqual(defaults.effective(agent: agent).gitBranch, "example-agent")
        let path = fixture.appendingPathComponent("scout.json")
        for (json, delivery, action) in [
            ("{\"delivery\":\"local\",\"gitBranch\":\"develop\"}", Delivery.local, GitAction.commit),
            ("{\"delivery\":\"git\",\"gitAction\":\"pr\",\"gitBranch\":\"develop\"}", .git, .pr),
            ("{\"gitAction\":\"push\",\"gitBranch\":\"develop\"}", .git, .push),
        ] {
            try Data(json.utf8).write(to: path)
            let configuration = try Configuration.load(workspace: repository, agent: agent)
            XCTAssertEqual(configuration.delivery, delivery)
            XCTAssertEqual(configuration.gitAction, action)
            XCTAssertEqual(configuration.gitBranch, "develop")
            XCTAssertEqual(configuration.effective(agent: agent).gitBranch, "develop")
        }
        for json in ["{\"delivery\":\"local\"}", "{\"delivery\":\"git\",\"gitAction\":\"pr\"}"] {
            try Data(json.utf8).write(to: path)
            XCTAssertNil(try Configuration.load(workspace: repository, agent: agent).effective(agent: agent).gitBranch)
        }
        for json in ["{\"delivery\":\"branch\"}", "{\"delivery\":42}", "{\"gitBranch\":\"\"}"] {
            try Data(json.utf8).write(to: path)
            XCTAssertThrowsError(try Configuration.load(workspace: repository, agent: agent))
        }
    }

    func testDeliveryDecodingAndRemovedSettings() throws {
        for delivery in Delivery.allCases {
            for action in GitAction.allCases {
                let json = "{\"delivery\":\"\(delivery.rawValue)\",\"gitAction\":\"\(action.rawValue)\"}"
                let config = try JSONDecoder().decode(Configuration.self, from: Data(json.utf8))
                XCTAssertEqual(config.delivery, delivery)
                XCTAssertEqual(config.gitAction, action)
                let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
                XCTAssertEqual(encoded["delivery"] as? String, delivery.rawValue)
                XCTAssertEqual(encoded["gitAction"] as? String, action.rawValue)
                XCTAssertNil(encoded["push"])
            }
        }
        for json in [
            "{\"delivery\":\"commit\"}", "{\"delivery\":\"push\"}", "{\"delivery\":\"pr\"}", "{\"push\":true}", "{\"push\":false}",
            "{\"delivery\":\"git\",\"push\":false}",
        ] { XCTAssertThrowsError(try JSONDecoder().decode(Configuration.self, from: Data(json.utf8)), json) }
    }

    func testConfigurationErrorsIdentifySourceAndUnknownSettings() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let commands = CommandRunner()
        XCTAssertEqual(try commands.run("/usr/bin/env", ["git", "init", "-b", "main"], cwd: fixture).status, 0)
        XCTAssertEqual(
            try commands.run(
                "/usr/bin/env",
                [
                    "git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty",
                    "-m", "Initial",
                ], cwd: fixture
            ).status, 0)
        // A unique namespace keeps the fixture independent of user configuration.
        let agent = AgentDefinition(name: "Fixture", executableName: "fixture-" + UUID().uuidString)
        let path = fixture.appendingPathComponent(agent.executableName + ".json")
        let repository = try Workspace(at: fixture)
        for json in [
            "{\"delivery\":\"commit\"}", "{\"delivery\":\"push\"}", "{\"delivery\":\"pr\"}", "{\"push\":true}", "{\"push\":false}", "[]",
            "{", "{\"maxIterations\":\"three\"}", "{\"maxIterations\":0}", "{\"verificaton\":[],\"maxIteration\":3}",
        ] {
            try Data(json.utf8).write(to: path)
            XCTAssertThrowsError(try Configuration.load(workspace: repository, agent: agent)) { error in
                XCTAssertTrue(String(describing: error).contains(path.path), "\(error)")
                if json.contains("verificaton") {
                    XCTAssertTrue(String(describing: error).contains("Unknown settings: maxIteration, verificaton"))
                }
            }
        }
    }

    func testDefaultEncodingIncludesAutomaticSettingsAsNull() throws {
        let data = try JSONEncoder().encode(Configuration(agent: .testAgent))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object.count, 31)
        XCTAssertEqual(object["taskReports"] as? Bool, true)
        for key in [
            "reviewerHarness", "reviewerCommand", "missionName", "completionCriteria", "harnesses", "prompt", "ollamaModel",
            "harness", "customCommand", "gitBranch", "base", "baseline", "verification",
        ] { XCTAssertTrue(object[key] is NSNull, "Expected null default for \(key)") }
        let decoded = try JSONDecoder().decode(Configuration.self, from: data)
        try decoded.validate()
        XCTAssertEqual(decoded.maxIterations, 1)
        XCTAssertEqual(decoded.failureLimit, 3)
        XCTAssertEqual(decoded.saturationLimit, 2)
        XCTAssertEqual(decoded.instructions, "")
        XCTAssertEqual(decoded.protectedPaths, [])
        XCTAssertEqual(decoded.timeoutSeconds, 1800)
        XCTAssertEqual(decoded.maxChangedFiles, 12)
        XCTAssertEqual(decoded.ollamaHost, "http://127.0.0.1:11434")
        XCTAssertEqual(decoded.ollamaMaxTurns, 40)
        XCTAssertEqual(decoded.ollamaContextLength, 32768)
        XCTAssertEqual(decoded.gitIdentity, Configuration(agent: .testAgent).gitIdentity)
    }

    func testOllamaSettingsAcceptLANHostAndRejectInvalidValues() throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.ollamaHost = "http://192.168.1.50:11434"
        configuration.ollamaModel = "local-model:latest"
        XCTAssertNoThrow(try configuration.validate())
        for host in [
            "localhost:11434", "file:///tmp/ollama", "http://", "http://user:secret@localhost:11434",
            "http://localhost:11434?model=x",
        ] {
            configuration.ollamaHost = host
            XCTAssertThrowsError(try configuration.validate(), host)
        }
        configuration.ollamaHost = Configuration(agent: .testAgent).ollamaHost
        configuration.ollamaMaxTurns = 0
        XCTAssertThrowsError(try configuration.validate())
        configuration.ollamaMaxTurns = 40
        configuration.ollamaContextLength = 0
        XCTAssertThrowsError(try configuration.validate())
    }

    func testTimeoutValidationRequiresFinitePositiveValueWithinOneDay() throws {
        var configuration = Configuration(agent: .testAgent)
        for timeout in [Double.nan, .infinity, -.infinity, -1, 0, 86400.0.nextUp] {
            configuration.timeoutSeconds = timeout
            XCTAssertThrowsError(try configuration.validate(), "Accepted timeout: \(timeout)")
        }
        for timeout in [0.001, 1800, 86400] {
            configuration.timeoutSeconds = timeout
            XCTAssertNoThrow(try configuration.validate(), "Rejected timeout: \(timeout)")
        }
    }
}
