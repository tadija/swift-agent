import XCTest
@testable import SwiftAgentKit

final class CLIHelpTests: XCTestCase {
    func testGenericHelpIsBriefAndIncludesCommandsAndScaffolding() {
        let text = AgentCLI.helpText(agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
        XCTAssertTrue(text.contains("Usage: swag <command> [options]"))
        XCTAssertTrue(text.contains("swag run --mission documentation --count 3"))
        XCTAssertTrue(text.contains("scaffold an agent package (init NAME)"))
        XCTAssertTrue(text.contains("mission          List discovered missions"))
        XCTAssertTrue(text.contains("harness          List built-in harness availability"))
        XCTAssertTrue(text.contains("update           Update"))
        XCTAssertTrue(text.contains("swag <command> --help"))
        // Top-level help stays single-screen; full options live under `<command> --help`.
        XCTAssertFalse(text.contains("--ollama-model"))
        XCTAssertFalse(text.contains("Schedule subcommands:"))
        XCTAssertLessThanOrEqual(text.split(separator: "\n", omittingEmptySubsequences: false).count, 30)
    }

    func testOptionalOverviewUsesProductCopyAndAvailableCommands() {
        let agent = AgentDefinition(name: "Scout", executableName: "scout")
        XCTAssertNil(AgentCLI.overviewText(agent: agent, sourceUpdateEnabled: false, help: CLIHelp()))
        let help = CLIHelp(
            summary: "Small improvements.", examples: ["scout run"], documentationURL: "https://example.com",
            overview: "Improve the workspace.")
        let text = AgentCLI.overviewText(agent: agent, sourceUpdateEnabled: false, help: help)!
        XCTAssertTrue(text.contains("Improve the workspace."))
        XCTAssertTrue(text.contains("Examples:\n  scout run"))
        XCTAssertTrue(text.contains("scout <command> --help"))
        XCTAssertTrue(text.contains("scout run --help"))
        XCTAssertFalse(text.contains("scout update"))
        XCTAssertTrue(AgentCLI.overviewText(agent: agent, sourceUpdateEnabled: true, help: help)!.contains("scout update"))
        XCTAssertTrue(
            AgentCLI.commandHelpText(
                for: "run", agent: agent, sourceUpdateEnabled: false, scaffoldingEnabled: false, help: help
            ).contains("Work & iterations:"))
    }

    func testProductCopyKeepsSharedOptionsAndProductDefaults() {
        let agent = AgentDefinition(
            name: "Example Agent", executableName: "example-agent", delivery: .git, gitBranch: "example-agent")
        let help = CLIHelp(
            summary: "Small improvements.", examples: ["example-agent run"],
            documentationURL: "https://example.com/example-agent")
        let topLevel = AgentCLI.helpText(agent: agent, sourceUpdateEnabled: false, scaffoldingEnabled: false, help: help)
        XCTAssertTrue(topLevel.contains("Example Agent — Small improvements."))
        XCTAssertTrue(topLevel.contains("Examples:\n  example-agent run\n"))
        XCTAssertTrue(topLevel.contains("Docs: https://example.com/example-agent"))
        XCTAssertFalse(topLevel.contains("example-agent run --mission documentation"))
        XCTAssertFalse(topLevel.contains("scaffold an agent package"))
        XCTAssertFalse(topLevel.contains("update           Update"))

        let runHelp = AgentCLI.commandHelpText(
            for: "run", agent: agent, sourceUpdateEnabled: false, scaffoldingEnabled: false, help: help)
        XCTAssertTrue(runHelp.contains("local or git (default: git)"))
        XCTAssertTrue(runHelp.contains("--completion TEXT"))
        XCTAssertTrue(runHelp.contains("Flows:"))
        XCTAssertTrue(runHelp.contains("Delivery & Git:"))
    }

    func testStructuredFormatDetectionHandlesFlagsAndOptionValues() {
        XCTAssertTrue(AgentCLI.detectStructuredFormat(in: ["run", "--yolo", "--format", "jsonl"]))
        XCTAssertTrue(AgentCLI.detectStructuredFormat(in: ["run", "--verbose", "--format=jsonl"]))
        XCTAssertTrue(AgentCLI.detectStructuredFormat(in: ["run", "--unknown-flag", "--format", "jsonl"]))
        XCTAssertTrue(AgentCLI.detectStructuredFormat(in: ["run", "stray-positional", "--format", "jsonl"]))
        XCTAssertFalse(AgentCLI.detectStructuredFormat(in: ["run", "--instructions", "--format", "--format", "text"]))
        XCTAssertTrue(
            AgentCLI.detectStructuredFormat(in: ["run", "--instructions", "jsonl", "--skip-checks", "--format", "jsonl"]))

        XCTAssertEqual(AgentCLI.detectWorkspaceTrustFlags(in: ["run", "--trust-workspace"]).trust, true)
        XCTAssertEqual(AgentCLI.detectWorkspaceTrustFlags(in: ["run", "--no-workspace-config"]).ignore, true)
        XCTAssertEqual(
            AgentCLI.detectWorkspaceTrustFlags(in: ["run", "--instructions", "--no-workspace-config"]).ignore, false)
        XCTAssertEqual(AgentCLI.detectWorkspaceTrustFlags(in: ["run", "--", "--trust-workspace"]).trust, false)
    }

    func testPerCommandHelpIsFocusedAndSupportsShortFlagAndHelpSubcommand() {
        XCTAssertEqual(AgentCLI.helpTarget(for: ["run", "--help"]), "run")
        XCTAssertEqual(AgentCLI.helpTarget(for: ["run", "-h"]), "run")
        XCTAssertEqual(AgentCLI.helpTarget(for: ["help", "schedule"]), "schedule")
        XCTAssertEqual(AgentCLI.helpTarget(for: ["schedule", "add", "-h"]), "schedule")
        XCTAssertEqual(AgentCLI.helpTarget(for: ["task", "add", "--help"]), "task")
        XCTAssertEqual(AgentCLI.helpTarget(for: ["mission", "list", "--help"]), "mission")
        XCTAssertNil(AgentCLI.helpTarget(for: ["help", "unknown"]))

        let statusHelp = AgentCLI.commandHelpText(
            for: "status", agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
        XCTAssertTrue(statusHelp.contains("Usage: swag status"))
        XCTAssertTrue(statusHelp.contains("--format FORMAT"))
        XCTAssertFalse(statusHelp.contains("Work & iterations:"))

        let runHelp = AgentCLI.commandHelpText(
            for: "run", agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
        XCTAssertTrue(runHelp.contains("Usage: swag run"))
        XCTAssertTrue(runHelp.contains("Work & iterations:"))
        XCTAssertTrue(runHelp.contains("Flows:"))
        XCTAssertTrue(runHelp.contains("Harness & review:"))
        XCTAssertTrue(runHelp.contains("Delivery & Git:"))
        XCTAssertTrue(runHelp.contains("Workspace & execution:"))
        XCTAssertFalse(runHelp.contains("Schedule subcommands:"))

        let scheduleHelp = AgentCLI.commandHelpText(
            for: "schedule", agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
        XCTAssertTrue(scheduleHelp.contains("Schedule subcommands:"))
        XCTAssertTrue(scheduleHelp.contains("install ID"))

        let taskHelp = AgentCLI.commandHelpText(
            for: "task", agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
        XCTAssertTrue(taskHelp.contains("Task subcommands:"))

        let historyHelp = AgentCLI.commandHelpText(
            for: "history", agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
        XCTAssertTrue(historyHelp.contains("--prune N"))

        let logsHelp = AgentCLI.commandHelpText(
            for: "logs", agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
        XCTAssertTrue(logsHelp.contains("--tail N"))
        XCTAssertTrue(logsHelp.contains("--checks"))
        XCTAssertEqual(AgentCLI.helpTarget(for: ["logs", "--help"]), "logs")

        let doctorHelp = AgentCLI.commandHelpText(
            for: "doctor", agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
        XCTAssertTrue(doctorHelp.contains("--check"))

        let initScaffoldHelp = AgentCLI.commandHelpText(
            for: "init", agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
        XCTAssertTrue(initScaffoldHelp.contains("init IDENTIFIER"))
        XCTAssertTrue(initScaffoldHelp.contains("--preset"))

        let initProductHelp = AgentCLI.commandHelpText(
            for: "init", agent: AgentDefinition(name: "Scout", executableName: "scout"), sourceUpdateEnabled: false,
            scaffoldingEnabled: false, help: CLIHelp())
        XCTAssertTrue(initProductHelp.contains("--preset NAME"))
        XCTAssertFalse(initProductHelp.contains("init IDENTIFIER"))
    }

    func testCLIOptionsNormalizationAndJSONFormatExtraction() throws {
        XCTAssertEqual(
            CLIOptions.normalize(["run", "--count=3", "--format=jsonl", "--verbose"]),
            ["run", "--count", "3", "--format", "jsonl", "--verbose"])
        XCTAssertEqual(CLIOptions.normalize(["run", "--", "--count=3"]), ["run", "--", "--count=3"])
        let extracted = try CLIOptions.extractFormat(from: ["--limit=5", "--format=json"])
        XCTAssertEqual(extracted.format, .json)
        XCTAssertEqual(extracted.remaining, ["--limit", "5"])
        XCTAssertThrowsError(try CLIOptions.extractFormat(from: ["--format", "xml"]))
    }

    func testRunHelpDocumentsEverySupportedRunOptionAndFlag() {
        let runHelp = AgentCLI.commandHelpText(
            for: "run", agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
        for option in AgentCLI.runFlags.union(AgentCLI.runValueOptions) {
            XCTAssertTrue(runHelp.contains(option), "Missing option \(option) from 'run --help'")
        }
    }

    func testRunDurationFormatting() {
        XCTAssertEqual(AgentCLI.formatDuration(0.04), "0.0s")
        XCTAssertEqual(AgentCLI.formatDuration(12.34), "12.3s")
        XCTAssertEqual(AgentCLI.formatDuration(59.9), "59.9s")
        XCTAssertEqual(AgentCLI.formatDuration(245), "4m 05s")
        XCTAssertEqual(AgentCLI.formatDuration(3723.4), "1h 02m 03s")
    }

    func testShellCompletionGeneratesScriptsForZshBashAndFish() {
        for shell in ShellCompletion.Shell.allCases {
            let script = ShellCompletion.generate(for: shell, executable: "swag", sourceUpdateEnabled: true)
            XCTAssertTrue(script.contains("swag"), "\(shell)")
            XCTAssertTrue(script.contains("schedule"), "\(shell)")
            XCTAssertTrue(script.contains("completion"), "\(shell)")
            XCTAssertTrue(script.contains("update"), "\(shell)")
            XCTAssertTrue(script.contains(shell == .fish ? "stream" : "--stream"), "\(shell)")
            for spec in CLICommandSpec.specs(sourceUpdateEnabled: true) {
                XCTAssertTrue(script.contains(spec.name), "\(shell) missing command \(spec.name)")
                for sub in spec.subcommands {
                    XCTAssertTrue(script.contains(sub), "\(shell) missing subcommand \(spec.name) \(sub)")
                }
                for opt in spec.options {
                    let needle = shell == .fish ? String(opt.dropFirst(2)) : opt
                    XCTAssertTrue(script.contains(needle), "\(shell) missing option \(spec.name) \(opt)")
                }
            }
        }
        let withoutUpdate = ShellCompletion.generate(for: .zsh, executable: "scout", sourceUpdateEnabled: false)
        XCTAssertTrue(withoutUpdate.contains("#compdef scout"))
        XCTAssertFalse(withoutUpdate.contains("'update'"))
        XCTAssertEqual(AgentCLI.helpTarget(for: ["completion", "--help"]), "completion")
        XCTAssertEqual(AgentCLI.helpTarget(for: ["clean", "--help"]), "clean")
        XCTAssertTrue(
            AgentCLI.commandHelpText(
                for: "clean", agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp()
            ).contains("--dry-run"))
        XCTAssertEqual(AgentCLI.helpTarget(for: ["schedule", "status", "--help"]), "schedule")
        XCTAssertEqual(AgentCLI.helpTarget(for: ["schedule", "logs", "--help"]), "schedule")

        // Verify option-value completions are emitted across all supported shells.
        for shell in ShellCompletion.Shell.allCases {
            let script = ShellCompletion.generate(for: shell, executable: "swag", sourceUpdateEnabled: true)
            for value in ["container", "strict", "boy-scout", "gitlab", "jsonl"] {
                XCTAssertTrue(script.contains(value), "\(shell) missing option value \(value)")
            }
        }
    }

    func testScheduleAddSupportsExpandedRunFlags() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = root.appendingPathComponent("workspace")
        let data = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let scheduler = try Scheduler(dataDirectory: data, agent: .generic)
        let schedule = try scheduler.add(
            repository: workspace, executable: "/usr/local/bin/swag", at: "03:00", duration: "2h", days: "weekdays",
            mission: "boy-scout", count: 4, mode: .standard, delivery: .git, harness: "codex,claude", reviewer: "agy",
            sandbox: .strict, action: .pr, forge: .gitlab, branch: "auto/night", base: "main",
            instructions: "Keep edits minimal.", yolo: true, skipChecks: true)
        XCTAssertEqual(schedule.reviewer, "agy")
        XCTAssertEqual(schedule.sandbox, .strict)
        XCTAssertEqual(schedule.action, .pr)
        XCTAssertEqual(schedule.forge, .gitlab)
        XCTAssertEqual(schedule.branch, "auto/night")
        XCTAssertEqual(schedule.base, "main")
        XCTAssertEqual(schedule.instructions, "Keep edits minimal.")
        XCTAssertEqual(schedule.yolo, true)
        XCTAssertEqual(schedule.skipChecks, true)

        let script = try String(contentsOf: scheduler.directory.appendingPathComponent(schedule.id + ".sh"), encoding: .utf8)
        for expected in [
            "--reviewer 'agy'", "--sandbox 'strict'", "--action 'pr'", "--forge 'gitlab'", "--branch 'auto/night'",
            "--base 'main'", "--instructions 'Keep edits minimal.'", "--yolo", "--skip-checks",
        ] { XCTAssertTrue(script.contains(expected), "Missing \(expected) in:\n\(script)") }
    }

    func testScheduleAddSupportsFlowAndRejectsMissionConflict() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = root.appendingPathComponent("workspace")
        let data = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let scheduler = try Scheduler(dataDirectory: data, agent: .generic)
        let namedSchedule = try scheduler.add(
            repository: workspace, executable: "/usr/local/bin/swag", at: "02:30", duration: "2h", flow: "audit")
        XCTAssertEqual(namedSchedule.flow, "audit")
        XCTAssertNil(namedSchedule.mission)
        let namedScript = try String(
            contentsOf: scheduler.directory.appendingPathComponent(namedSchedule.id + ".sh"), encoding: .utf8)
        XCTAssertTrue(namedScript.contains("--flow 'audit'"))
        XCTAssertFalse(namedScript.contains("--mission"))

        let pathSchedule = try scheduler.add(
            repository: workspace, executable: "/usr/local/bin/swag", at: "03:30", duration: "2h", flow: "flows/nightly.json")
        let resolvedFlowPath = workspace.appendingPathComponent("flows/nightly.json").standardizedFileURL
            .resolvingSymlinksInPath().path
        XCTAssertEqual(URL(fileURLWithPath: try XCTUnwrap(pathSchedule.flow)).resolvingSymlinksInPath().path, resolvedFlowPath)
        let pathScript = try String(
            contentsOf: scheduler.directory.appendingPathComponent(pathSchedule.id + ".sh"), encoding: .utf8)
        XCTAssertTrue(pathScript.contains("--flow '\(try XCTUnwrap(pathSchedule.flow))'"))

        XCTAssertThrowsError(
            try scheduler.add(
                repository: workspace, executable: "/usr/local/bin/swag", at: "04:00", duration: "1h", mission: "documentation",
                flow: "audit"))
        for badFlow in ["", " ", "-bad", ".", "..", "bad\nflow"] {
            XCTAssertThrowsError(
                try scheduler.add(
                    repository: workspace, executable: "/usr/local/bin/swag", at: "04:00", duration: "1h", flow: badFlow))
        }

        let scheduleHelp = AgentCLI.commandHelpText(
            for: "schedule", agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
        XCTAssertTrue(scheduleHelp.contains("--flow NAME|PATH"))
        XCTAssertTrue(scheduleHelp.contains("-C, --workspace DIR"))
    }

    func testExtractAndResolveWorkspaceDirectoryHandlesGlobalAndCommandPositions() throws {
        let globalShort = try CLIOptions.extractWorkspace(from: ["-C", "/tmp/project", "doctor", "--check"])
        XCTAssertEqual(globalShort.workspace, "/tmp/project")
        XCTAssertEqual(globalShort.remaining, ["doctor", "--check"])

        let globalLongEq = try CLIOptions.extractWorkspace(from: ["--workspace=/tmp/project", "status", "--format", "json"])
        XCTAssertEqual(globalLongEq.workspace, "/tmp/project")
        XCTAssertEqual(globalLongEq.remaining, ["status", "--format", "json"])

        let afterCommand = try CLIOptions.extractWorkspace(from: ["run", "--count", "2", "--workspace", "/tmp/project"])
        XCTAssertEqual(afterCommand.workspace, "/tmp/project")
        XCTAssertEqual(afterCommand.remaining, ["run", "--count", "2"])

        // Option values matching -C / --workspace must not be misinterpreted as workspace flags.
        let preservedInstruction = try CLIOptions.extractWorkspace(from: [
            "run", "--instructions", "--workspace", "--mission", "audit",
        ])
        XCTAssertNil(preservedInstruction.workspace)
        XCTAssertEqual(preservedInstruction.remaining, ["run", "--instructions", "--workspace", "--mission", "audit"])

        let preservedThenReal = try CLIOptions.extractWorkspace(from: ["run", "--instructions", "-C", "-C", "/tmp/project"])
        XCTAssertEqual(preservedThenReal.workspace, "/tmp/project")
        XCTAssertEqual(preservedThenReal.remaining, ["run", "--instructions", "-C"])

        let afterDoubleDash = try CLIOptions.extractWorkspace(from: ["run", "--", "-C", "/tmp/project"])
        XCTAssertNil(afterDoubleDash.workspace)
        XCTAssertEqual(afterDoubleDash.remaining, ["run", "--", "-C", "/tmp/project"])

        XCTAssertThrowsError(try CLIOptions.extractWorkspace(from: ["-C"]))
        XCTAssertThrowsError(try CLIOptions.extractWorkspace(from: ["--workspace="]))
        XCTAssertThrowsError(try CLIOptions.extractWorkspace(from: ["-C", "/a", "status", "--workspace", "/b"]))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("repo")
        let file = root.appendingPathComponent("plain.txt")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertEqual(
            try CLIOptions.resolveWorkspaceDirectory("repo", currentDirectory: root).path, dir.standardizedFileURL.path)
        XCTAssertThrowsError(try CLIOptions.resolveWorkspaceDirectory("missing", currentDirectory: root))
        XCTAssertThrowsError(try CLIOptions.resolveWorkspaceDirectory("plain.txt", currentDirectory: root))
    }

    func testInitRoutesUnknownFlagsToValidationAndRespectsWorkspaceFlag() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = root.appendingPathComponent("ws")
        let scaffoldParent = root.appendingPathComponent("scaffold")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: scaffoldParent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertThrowsError(try AgentCLI.initCommand(args: ["init", "--unknown"], directory: workspace, agent: .generic)) {
            error in XCTAssertTrue(String(describing: error).contains("Unknown init option: --unknown"))
        }

        let unknownExit = await AgentCLI.run(
            agent: .generic, arguments: ["-C", workspace.path, "init", "--unknown"], scaffoldingVersion: "0.2.0")
        XCTAssertEqual(unknownExit, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("swag.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("--unknown").path))

        let presetExit = await AgentCLI.run(
            agent: .generic, arguments: ["-C", workspace.path, "init", "--preset=node"], scaffoldingVersion: "0.2.0")
        XCTAssertEqual(presetExit, 0)
        let createdConfig = try String(contentsOf: workspace.appendingPathComponent("swag.json"), encoding: .utf8)
        XCTAssertTrue(createdConfig.contains("npm test"))

        let scaffoldExit = await AgentCLI.run(
            agent: .generic, arguments: ["init", "demo-agent", "--workspace", scaffoldParent.path], scaffoldingVersion: "0.2.0")
        XCTAssertEqual(scaffoldExit, 0)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: scaffoldParent.appendingPathComponent("demo-agent/Package.swift").path))

        let missingCmdExit = await AgentCLI.run(agent: .generic, arguments: ["-C", workspace.path])
        XCTAssertEqual(missingCmdExit, 1)
        let unsupportedExit = await AgentCLI.run(agent: .generic, arguments: ["-C", workspace.path, "update"])
        XCTAssertEqual(unsupportedExit, 1)
    }
}
