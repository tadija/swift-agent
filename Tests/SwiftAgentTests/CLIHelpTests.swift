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
        XCTAssertTrue(doctorHelp.contains("--trust-workspace"))
        XCTAssertTrue(doctorHelp.contains("--no-workspace-config"))

        let squashHelp = AgentCLI.commandHelpText(
            for: "squash", agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
        XCTAssertTrue(squashHelp.contains("--harness"))
        XCTAssertFalse(squashHelp.contains("--ai"))
        XCTAssertFalse(squashHelp.contains("--no-ai"))
        XCTAssertTrue(squashHelp.contains("--identity"))
        XCTAssertTrue(squashHelp.contains("--trust-workspace"))
        XCTAssertTrue(squashHelp.contains("--no-workspace-config"))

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
                    let needle: String
                    if shell == .fish {
                        needle = opt.hasPrefix("--") ? "-l '\(opt.dropFirst(2))'" : "-s \(opt.dropFirst())"
                    } else {
                        needle = opt
                    }
                    XCTAssertTrue(script.contains(needle), "\(shell) missing option \(spec.name) \(opt)")
                }
            }
            // Short flags -C and -m are derived from the canonical spec and emitted across all shells.
            XCTAssertTrue(script.contains(shell == .fish ? "-s C -l 'workspace'" : "-C"), "\(shell) missing -C")
            XCTAssertTrue(script.contains(shell == .fish ? "-s m -l 'message'" : "-m"), "\(shell) missing -m")
        }
        let withoutUpdate = ShellCompletion.generate(
            for: .zsh, executable: "scout", sourceUpdateEnabled: false, scaffoldingEnabled: false)
        XCTAssertTrue(withoutUpdate.contains("#compdef scout"))
        XCTAssertFalse(withoutUpdate.contains("'update'"))
        XCTAssertFalse(withoutUpdate.contains("'--repository'"))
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
            let prefix = shell == .fish ? "__swag" : "_swag"
            XCTAssertTrue(script.contains("\(prefix)_missions"), "\(shell) missing dynamic missions helper")
            XCTAssertTrue(script.contains("\(prefix)_flows"), "\(shell) missing dynamic flows helper")
            XCTAssertTrue(script.contains("\(prefix)_workspace_dir"), "\(shell) missing workspace dir helper")
        }
    }

    func testShellCompletionScriptsPassSyntaxAndCompleteDynamicMissionsAndFlows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swag-comp-" + UUID().uuidString)
        let binDir = root.appendingPathComponent("bin")
        let customWS = root.appendingPathComponent("custom ws")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: customWS, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bashScript = ShellCompletion.generate(for: .bash, executable: "swag", sourceUpdateEnabled: true)
        let zshScript = ShellCompletion.generate(for: .zsh, executable: "swag", sourceUpdateEnabled: true)
        let bashFile = root.appendingPathComponent("swag.bash")
        let zshFile = root.appendingPathComponent("swag.zsh")
        try Data(bashScript.utf8).write(to: bashFile)
        try Data(zshScript.utf8).write(to: zshFile)

        let runner = CommandRunner()
        let bashSyntax = try runner.run("/usr/bin/env", ["bash", "-n", bashFile.path], cwd: root, timeout: 10)
        XCTAssertEqual(bashSyntax.status, 0, bashSyntax.output)

        if (try? runner.run("/usr/bin/env", ["sh", "-c", "command -v zsh >/dev/null 2>&1"], cwd: root, timeout: 10).status) == 0
        {
            let zshSyntax = try runner.run("/usr/bin/env", ["zsh", "-n", zshFile.path], cwd: root, timeout: 10)
            XCTAssertEqual(zshSyntax.status, 0, zshSyntax.output)
        }

        // Install a stub `swag` binary returning dynamic workspace missions/flows (and respecting -C).
        let stub = binDir.appendingPathComponent("swag")
        let stubScript = """
            #!/bin/sh
            if [ "${STUB_FAIL:-0}" = "1" ]; then exit 1; fi
            ws=""
            if [ "$1" = "-C" ]; then
              ws="$2"
              shift 2
            fi
            if [ "$1" = "mission" ] && [ "$2" = "list" ]; then
              if [ "$ws" = "\(customWS.path)" ]; then
                printf 'ws-scoped-mission [workspace]: Scoped mission\\n'
              else
                printf 'custom-ws-mission [workspace]: Workspace mission\\n'
              fi
              printf 'audit [bundled]: Audit\\n'
              exit 0
            fi
            if [ "$1" = "flow" ] && [ "$2" = "list" ]; then
              if [ "$ws" = "\(customWS.path)" ]; then
                printf 'ws-scoped-flow [workspace]: Scoped flow\\n'
              else
                printf 'custom-ws-flow [workspace]: Workspace flow\\n'
              fi
              printf 'audit [bundled]: Audit flow\\n'
              exit 0
            fi
            exit 1
            """
        try Data(stubScript.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)

        let pathEnv = binDir.path + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")
        let probe = """
            set -e
            . '\(bashFile.path)'
            COMP_WORDS=(swag run --mission '')
            COMP_CWORD=3
            _swag_completions
            printf 'RUN_MISSION=%s\\n' "${COMPREPLY[*]}"

            COMP_WORDS=(swag run --flow '')
            COMP_CWORD=3
            _swag_completions
            printf 'RUN_FLOW=%s\\n' "${COMPREPLY[*]}"

            COMP_WORDS=(swag -C '\(customWS.path)' mission '')
            COMP_CWORD=4
            _swag_completions
            printf 'SCOPED_MISSION=%s\\n' "${COMPREPLY[*]}"

            COMP_WORDS=(swag -C '\(customWS.path)' flow '')
            COMP_CWORD=4
            _swag_completions
            printf 'SCOPED_FLOW=%s\\n' "${COMPREPLY[*]}"

            STUB_FAIL=1 COMP_WORDS=(swag run --mission '')
            COMP_CWORD=3
            STUB_FAIL=1 _swag_completions
            printf 'FALLBACK_MISSION=%s\\n' "${COMPREPLY[*]}"

            STUB_FAIL=1 COMP_WORDS=(swag run --flow '')
            COMP_CWORD=3
            STUB_FAIL=1 _swag_completions
            printf 'FALLBACK_FLOW=%s\\n' "${COMPREPLY[*]}"

            COMP_WORDS=(swag squash --id)
            COMP_CWORD=2
            _swag_completions
            printf 'SQUASH_IDENTITY=%s\\n' "${COMPREPLY[*]}"
            """
        let result = try runner.run(
            "/usr/bin/env", ["bash", "-c", probe], cwd: root, timeout: 10, environment: ["PATH": pathEnv])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.stdout.contains("RUN_MISSION=custom-ws-mission audit"), result.stdout)
        XCTAssertTrue(result.stdout.contains("RUN_FLOW=custom-ws-flow audit"), result.stdout)
        XCTAssertTrue(result.stdout.contains("SCOPED_MISSION=list ws-scoped-mission audit --help"), result.stdout)
        XCTAssertTrue(result.stdout.contains("SCOPED_FLOW=list status ws-scoped-flow audit --help"), result.stdout)
        XCTAssertTrue(result.stdout.contains("FALLBACK_MISSION=") && result.stdout.contains("boy-scout"), result.stdout)
        XCTAssertTrue(result.stdout.contains("FALLBACK_FLOW=") && result.stdout.contains("plan-and-build"), result.stdout)
        XCTAssertTrue(result.stdout.contains("SQUASH_IDENTITY=--identity"), result.stdout)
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

    func testWorkspaceTrustPolicyResolutionAndConflictValidation() throws {
        let defaultPolicy = try WorkspaceTrustPolicy.resolve(
            trustWorkspace: false, ignoreWorkspaceConfig: false, environment: [:])
        XCTAssertTrue(defaultPolicy.includeWorkspaceConfig)
        XCTAssertFalse(defaultPolicy.requireTrustedWorkspaceConfig)
        XCTAssertFalse(defaultPolicy.suppressRiskWarnings)

        let strictEnv = ["SWAG_REQUIRE_TRUSTED_WORKSPACE": "1"]
        let strictPolicy = try WorkspaceTrustPolicy.resolve(
            trustWorkspace: false, ignoreWorkspaceConfig: false, environment: strictEnv)
        XCTAssertTrue(strictPolicy.includeWorkspaceConfig)
        XCTAssertTrue(strictPolicy.requireTrustedWorkspaceConfig)
        XCTAssertFalse(strictPolicy.suppressRiskWarnings)

        let trustedPolicy = try WorkspaceTrustPolicy.resolve(
            trustWorkspace: true, ignoreWorkspaceConfig: false, environment: strictEnv)
        XCTAssertTrue(trustedPolicy.includeWorkspaceConfig)
        XCTAssertFalse(trustedPolicy.requireTrustedWorkspaceConfig)
        XCTAssertTrue(trustedPolicy.suppressRiskWarnings)

        let ignoredPolicy = try WorkspaceTrustPolicy.resolve(
            trustWorkspace: false, ignoreWorkspaceConfig: true, environment: strictEnv)
        XCTAssertFalse(ignoredPolicy.includeWorkspaceConfig)
        XCTAssertTrue(ignoredPolicy.suppressRiskWarnings)

        XCTAssertThrowsError(
            try WorkspaceTrustPolicy.resolve(trustWorkspace: true, ignoreWorkspaceConfig: true, environment: strictEnv)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("Choose either --trust-workspace or --no-workspace-config"))
        }
    }

    func testDoctorCommandEnforcesWorkspaceTrustForChecksAndSupportsTrustFlags() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swag-doctor-trust-" + UUID().uuidString)
        let workspace = root.appendingPathComponent("workspace")
        let userDir = root.appendingPathComponent("user-config")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let agent = AgentDefinition(name: "Doctor Trust", executableName: "doctor-trust-" + UUID().uuidString.lowercased())
        try Data(#"{"executor":"user-shell","tools":{"user-shell":["/bin/sh","-c","true","{prompt}"]},"verification":[]}"#.utf8)
            .write(to: userDir.appendingPathComponent("config.json"))

        let sentinel = workspace.appendingPathComponent("doctor-check-ran.txt")
        let workspaceConfig = """
            {
              "executor": "repo-shell",
              "tools": { "repo-shell": ["/bin/sh", "-c", "true", "{prompt}"] },
              "baseline": [],
              "verification": ["touch '\(sentinel.path)'"]
            }
            """
        try Data(workspaceConfig.utf8).write(to: workspace.appendingPathComponent(agent.executableName + ".json"))

        let runner = Runner(agent: agent)
        let strictEnv = ["SWAG_REQUIRE_TRUSTED_WORKSPACE": "1"]

        // Plain `doctor` (without --check) remains usable for inspecting workspace warnings.
        let inspectExit = try await AgentCLI.doctorCommand(
            args: ["doctor", "--format", "json"], directory: workspace, agent: agent, runner: runner, userDirectory: userDir,
            environment: strictEnv)
        XCTAssertEqual(inspectExit, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))

        // `doctor --check` fails closed under SWAG_REQUIRE_TRUSTED_WORKSPACE=1 before running commands.
        do {
            _ = try await AgentCLI.doctorCommand(
                args: ["doctor", "--check"], directory: workspace, agent: agent, runner: runner, userDirectory: userDir,
                environment: strictEnv)
            XCTFail("Expected doctor --check to fail closed for untrusted workspace config")
        } catch {
            let message = String(describing: error)
            XCTAssertTrue(message.contains("--trust-workspace"), message)
            XCTAssertTrue(message.contains("--no-workspace-config"), message)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))

        // `--no-workspace-config` ignores repo config and runs cleanly without triggering repo verification.
        let ignoredExit = try await AgentCLI.doctorCommand(
            args: ["doctor", "--check", "--no-workspace-config", "--format", "json"], directory: workspace, agent: agent,
            runner: runner, userDirectory: userDir, environment: strictEnv)
        XCTAssertEqual(ignoredExit, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))

        // `--trust-workspace` explicitly permits repo checks under SWAG_REQUIRE_TRUSTED_WORKSPACE=1.
        let trustedExit = try await AgentCLI.doctorCommand(
            args: ["doctor", "--check", "--trust-workspace", "--format", "json"], directory: workspace, agent: agent,
            runner: runner, userDirectory: userDir, environment: strictEnv)
        XCTAssertEqual(trustedExit, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))

        // Conflicting flags are rejected.
        do {
            _ = try await AgentCLI.doctorCommand(
                args: ["doctor", "--check", "--trust-workspace", "--no-workspace-config"], directory: workspace, agent: agent,
                runner: runner, userDirectory: userDir, environment: strictEnv)
            XCTFail("Expected conflicting trust flags to be rejected")
        } catch {
            XCTAssertTrue(String(describing: error).contains("Choose either --trust-workspace or --no-workspace-config"))
        }
    }

    func testSquashCommandEnforcesWorkspaceTrustAndSupportsTrustFlags() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swag-squash-trust-" + UUID().uuidString)
        let repoDir = root.appendingPathComponent("repo")
        let userDir = root.appendingPathComponent("user-config")
        let dataDir = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let commands = CommandRunner()
        func git(_ args: [String]) throws -> String {
            let result = try commands.run("/usr/bin/env", ["git"] + args, cwd: repoDir, timeout: 10)
            XCTAssertEqual(result.status, 0, result.output)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try git(["init", "-q", "-b", "main"])
        _ = try git(["config", "user.name", "Test User"])
        _ = try git(["config", "user.email", "test@example.invalid"])
        try Data("base\n".utf8).write(to: repoDir.appendingPathComponent("base.txt"))
        _ = try git(["add", "."])
        _ = try git(["commit", "-qm", "Initial"])
        let initialHead = try git(["rev-parse", "refs/heads/main"])

        _ = try git(["checkout", "-q", "-b", "feat/one"])
        try Data("one\n".utf8).write(to: repoDir.appendingPathComponent("one.txt"))
        _ = try git(["add", "."])
        _ = try git(["commit", "-qm", "Add one"])
        _ = try git(["checkout", "-q", "main"])

        let agent = AgentDefinition(name: "Squash Trust", executableName: "squash-trust-" + UUID().uuidString.lowercased())
        let sentinel = root.appendingPathComponent("repo-squash-tool-ran.txt")
        let workspaceConfig = """
            {
              "executor": "repo-summarizer",
              "tools": {
                "repo-summarizer": [
                  "/bin/sh",
                  "-c",
                  "touch '\(sentinel.path)'; printf 'Trusted repo squash summary\\n'",
                  "--",
                  "{prompt}"
                ]
              }
            }
            """
        try Data(workspaceConfig.utf8).write(to: repoDir.appendingPathComponent(agent.executableName + ".json"))

        let runner = Runner(agent: agent)
        let strictEnv = ["SWAG_REQUIRE_TRUSTED_WORKSPACE": "1"]

        // Fails closed under SWAG_REQUIRE_TRUSTED_WORKSPACE=1 without executing the repo tool or modifying main.
        do {
            try await AgentCLI.squashCommand(
                args: ["squash", "--branch", "feat/one", "--into", "main", "--format", "json"], directory: repoDir,
                agent: agent, runner: runner, userDirectory: userDir, dataDirectory: dataDir, environment: strictEnv)
            XCTFail("Expected squash to fail closed for untrusted workspace config")
        } catch {
            let message = String(describing: error)
            XCTAssertTrue(message.contains("--trust-workspace"), message)
            XCTAssertTrue(message.contains("--no-workspace-config"), message)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
        XCTAssertEqual(try git(["rev-parse", "refs/heads/main"]), initialHead)

        // `--no-workspace-config` ignores repo `swag.json` (and its custom tool) and squashes cleanly.
        try await AgentCLI.squashCommand(
            args: ["squash", "--branch", "feat/one", "--into", "main", "--no-workspace-config", "--format", "json"],
            directory: repoDir, agent: agent, runner: runner, userDirectory: userDir, dataDirectory: dataDir,
            environment: strictEnv)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
        let afterFirstSquash = try git(["rev-parse", "refs/heads/main"])
        XCTAssertNotEqual(afterFirstSquash, initialHead)
        XCTAssertEqual(try git(["show", "main:one.txt"]), "one")

        // `--trust-workspace` with `--harness` allows repo `swag.json` and runs its configured tool inside squash confinement
        // (blocking external host writes, or falling back deterministically when no OS sandbox is available).
        _ = try git(["checkout", "-q", "-b", "feat/two"])
        try Data("two\n".utf8).write(to: repoDir.appendingPathComponent("two.txt"))
        _ = try git(["add", "two.txt"])
        _ = try git(["commit", "-qm", "Add two"])
        _ = try git(["checkout", "-q", "main"])

        try await AgentCLI.squashCommand(
            args: [
                "squash", "--branch", "feat/two", "--into", "main", "--trust-workspace", "--harness", "repo-summarizer",
                "--format", "json",
            ], directory: repoDir, agent: agent, runner: runner, userDirectory: userDir, dataDirectory: dataDir,
            environment: strictEnv)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: sentinel.path),
            "Squash synthesis must confine CLI harnesses from writing outside their scratch directory")
        let expectedSubject = Sandbox.isLocalSandboxAvailable ? "Trusted repo squash summary" : "Add two"
        XCTAssertEqual(try git(["log", "-1", "--format=%s", "main"]), expectedSubject)

        // Default `squash` (without `--harness`) stays deterministic without invoking the repo tool.
        _ = try git(["checkout", "-q", "-b", "feat/three"])
        try Data("three\n".utf8).write(to: repoDir.appendingPathComponent("three.txt"))
        _ = try git(["add", "three.txt"])
        _ = try git(["commit", "-qm", "Add three"])
        _ = try git(["checkout", "-q", "main"])

        try await AgentCLI.squashCommand(
            args: ["squash", "--branch", "feat/three", "--into", "main", "--trust-workspace", "--format", "json"],
            directory: repoDir, agent: agent, runner: runner, userDirectory: userDir, dataDirectory: dataDir,
            environment: strictEnv)
        XCTAssertEqual(try git(["log", "-1", "--format=%s", "main"]), "Add three")

        // Removed `--ai` and `--no-ai` options are rejected.
        for removedFlag in ["--ai", "--no-ai"] {
            do {
                try await AgentCLI.squashCommand(
                    args: ["squash", "--branch", "feat/three", removedFlag], directory: repoDir, agent: agent, runner: runner,
                    userDirectory: userDir, dataDirectory: dataDir, environment: strictEnv)
                XCTFail("Expected \(removedFlag) to be rejected")
            } catch { XCTAssertTrue(String(describing: error).contains("Unknown squash option: \(removedFlag)")) }
        }

        // Conflicting flags are rejected.
        do {
            try await AgentCLI.squashCommand(
                args: ["squash", "--branch", "feat/two", "--trust-workspace", "--no-workspace-config"], directory: repoDir,
                agent: agent, runner: runner, userDirectory: userDir, dataDirectory: dataDir, environment: strictEnv)
            XCTFail("Expected conflicting trust flags to be rejected")
        } catch {
            XCTAssertTrue(String(describing: error).contains("Choose either --trust-workspace or --no-workspace-config"))
        }
    }

    func testSquashCommandIdentityOptionsPrecedenceAndValidation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swag-squash-identity-" + UUID().uuidString)
        let repoDir = root.appendingPathComponent("repo")
        let userDir = root.appendingPathComponent("user-config")
        let dataDir = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let commands = CommandRunner()
        func git(_ args: [String]) throws -> String {
            let result = try commands.run("/usr/bin/env", ["git"] + args, cwd: repoDir, timeout: 10)
            XCTAssertEqual(result.status, 0, result.output)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func makeBranch(_ name: String, file: String) throws {
            _ = try git(["checkout", "-q", "-b", name, "main"])
            try Data("\(name)\n".utf8).write(to: repoDir.appendingPathComponent(file))
            _ = try git(["add", file])
            _ = try git(["commit", "-qm", "Add \(file)"])
            _ = try git(["checkout", "-q", "main"])
        }
        func headIdentity() throws -> String { try git(["show", "-s", "--format=%an <%ae>|%cn <%ce>", "refs/heads/main"]) }

        _ = try git(["init", "-q", "-b", "main"])
        _ = try git(["config", "user.name", "Git Author"])
        _ = try git(["config", "user.email", "git-author@example.invalid"])
        try Data("base\n".utf8).write(to: repoDir.appendingPathComponent("base.txt"))
        _ = try git(["add", "."])
        _ = try git(["commit", "-qm", "Initial"])

        let agent = AgentDefinition(name: "Squash ID", executableName: "squash-id-" + UUID().uuidString.lowercased())
        let runner = Runner(agent: agent)
        let workspaceConfigURL = repoDir.appendingPathComponent(agent.executableName + ".json")
        let userConfigURL = userDir.appendingPathComponent("config.json")

        // 1. Default identity from AgentDefinition when neither config nor CLI specifies one.
        try makeBranch("feat/default", file: "default.txt")
        try await AgentCLI.squashCommand(
            args: ["squash", "--branch", "feat/default", "--into", "main", "--format", "json"], directory: repoDir,
            agent: agent, runner: runner, userDirectory: userDir, dataDirectory: dataDir, environment: [:])
        XCTAssertEqual(try headIdentity(), "\(agent.gitIdentity)|\(agent.gitIdentity)")

        // 2. User config overrides default.
        try Data(#"{"git":{"identity":"User Agent <user@example.invalid>"}}"#.utf8).write(to: userConfigURL)
        try makeBranch("feat/user-cfg", file: "user-cfg.txt")
        try await AgentCLI.squashCommand(
            args: ["squash", "--branch", "feat/user-cfg", "--into", "main", "--format", "json"], directory: repoDir,
            agent: agent, runner: runner, userDirectory: userDir, dataDirectory: dataDir, environment: [:])
        XCTAssertEqual(try headIdentity(), "User Agent <user@example.invalid>|User Agent <user@example.invalid>")

        // 3. Workspace swag.json overrides user config and default.
        try Data(#"{"git":{"identity":"Repo Agent <repo@example.invalid>"}}"#.utf8).write(to: workspaceConfigURL)
        try makeBranch("feat/repo-cfg", file: "repo-cfg.txt")
        try await AgentCLI.squashCommand(
            args: ["squash", "--branch", "feat/repo-cfg", "--into", "main", "--format", "json"], directory: repoDir,
            agent: agent, runner: runner, userDirectory: userDir, dataDirectory: dataDir, environment: [:])
        XCTAssertEqual(try headIdentity(), "Repo Agent <repo@example.invalid>|Repo Agent <repo@example.invalid>")

        // 4. `--identity "Name <email>"` overrides workspace and user config without modifying Git config.
        try makeBranch("feat/cli-name", file: "cli-name.txt")
        try await AgentCLI.squashCommand(
            args: [
                "squash", "--branch", "feat/cli-name", "--into", "main", "--identity", "CLI Squasher <cli@example.invalid>",
                "--format", "json",
            ], directory: repoDir, agent: agent, runner: runner, userDirectory: userDir, dataDirectory: dataDir,
            environment: [:])
        XCTAssertEqual(try headIdentity(), "CLI Squasher <cli@example.invalid>|CLI Squasher <cli@example.invalid>")
        XCTAssertEqual(try git(["config", "user.name"]), "Git Author")
        XCTAssertEqual(try git(["config", "user.email"]), "git-author@example.invalid")

        // 5. `--identity=VALUE` syntax also overrides workspace/user config.
        try makeBranch("feat/cli-eq", file: "cli-eq.txt")
        try await AgentCLI.squashCommand(
            args: [
                "squash", "--branch", "feat/cli-eq", "--into", "main", "--identity=Eq Squasher <eq@example.invalid>",
                "--format", "json",
            ], directory: repoDir, agent: agent, runner: runner, userDirectory: userDir, dataDirectory: dataDir,
            environment: [:])
        XCTAssertEqual(try headIdentity(), "Eq Squasher <eq@example.invalid>|Eq Squasher <eq@example.invalid>")

        // 6. `--identity git` overrides workspace/user config and uses configured Git identity.
        try makeBranch("feat/cli-git", file: "cli-git.txt")
        try await AgentCLI.squashCommand(
            args: ["squash", "--branch", "feat/cli-git", "--into", "main", "--identity", "git", "--format", "json"],
            directory: repoDir, agent: agent, runner: runner, userDirectory: userDir, dataDirectory: dataDir, environment: [:])
        XCTAssertEqual(try headIdentity(), "Git Author <git-author@example.invalid>|Git Author <git-author@example.invalid>")

        // 7. `git.identity: "git"` in workspace swag.json also uses configured Git identity.
        try Data(#"{"git":{"identity":"git"}}"#.utf8).write(to: workspaceConfigURL)
        try makeBranch("feat/repo-git", file: "repo-git.txt")
        try await AgentCLI.squashCommand(
            args: ["squash", "--branch", "feat/repo-git", "--into", "main", "--format", "json"], directory: repoDir,
            agent: agent, runner: runner, userDirectory: userDir, dataDirectory: dataDir, environment: [:])
        XCTAssertEqual(try headIdentity(), "Git Author <git-author@example.invalid>|Git Author <git-author@example.invalid>")

        // 8. Missing value and invalid identity values are rejected without advancing main.
        try makeBranch("feat/invalid", file: "invalid.txt")
        let headBeforeInvalid = try git(["rev-parse", "refs/heads/main"])
        do {
            try await AgentCLI.squashCommand(
                args: ["squash", "--branch", "feat/invalid", "--identity"], directory: repoDir, agent: agent, runner: runner,
                userDirectory: userDir, dataDirectory: dataDir, environment: [:])
            XCTFail("Expected missing value error for --identity")
        } catch {
            XCTAssertTrue(String(describing: error).localizedCaseInsensitiveContains("identity"), String(describing: error))
        }
        XCTAssertEqual(try git(["rev-parse", "refs/heads/main"]), headBeforeInvalid)

        for badIdentity in ["", "NameOnly", "Name <>", "Name <a b>", "Name\nInjected <a@b>"] {
            do {
                try await AgentCLI.squashCommand(
                    args: [
                        "squash", "--branch", "feat/invalid", "--into", "main", "--identity", badIdentity, "--format", "json",
                    ], directory: repoDir, agent: agent, runner: runner, userDirectory: userDir, dataDirectory: dataDir,
                    environment: [:])
                XCTFail("Expected invalid identity error for '\(badIdentity)'")
            } catch {
                XCTAssertTrue(
                    String(describing: error).localizedCaseInsensitiveContains("identity"),
                    "Unexpected error for '\(badIdentity)': \(error)")
            }
            XCTAssertEqual(try git(["rev-parse", "refs/heads/main"]), headBeforeInvalid)
        }
    }

    func testDiagnoseSupportsWorkspaceTrustAndIgnoreWorkspaceConfigOptions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = root.appendingPathComponent("workspace")
        let userDir = root.appendingPathComponent("user")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let agent = AgentDefinition(name: "Diagnose Trust", executableName: "diagtrust-" + UUID().uuidString.lowercased())
        try Data(#"{"executor":"user-tool","tools":{"user-tool":["/bin/sh","-c","true","{prompt}"]},"verification":[]}"#.utf8)
            .write(to: userDir.appendingPathComponent("config.json"))
        try Data(
            #"{"executor":"repo-tool","tools":{"repo-tool":["/bin/sh","-c","true","{prompt}"]},"verification":["true"]}"#.utf8
        ).write(to: workspace.appendingPathComponent(agent.executableName + ".json"))

        let runner = Runner(agent: agent)
        do {
            _ = try await runner.diagnose(at: workspace, userDirectory: userDir, requireTrustedWorkspaceConfig: true)
            XCTFail("Expected diagnose with requireTrustedWorkspaceConfig to reject risky workspace config")
        } catch { XCTAssertTrue(String(describing: error).contains("Untrusted workspace configuration")) }

        let ignored = try await runner.diagnose(
            at: workspace, userDirectory: userDir, includeWorkspaceConfig: false, requireTrustedWorkspaceConfig: true)
        XCTAssertEqual(ignored.harnesses, ["user-tool"])
        XCTAssertTrue(ignored.workspaceConfigWarnings.isEmpty)
        XCTAssertEqual(ignored.configuration.verification, [])
    }

    func testCanonicalCLISpecDrivesOptionsHelpAndWorkspaceExtraction() throws {
        // Every workspace command advertises both -C and --workspace, while non-workspace commands omit them.
        XCTAssertEqual(CLIOptions.workspaceCommands, CLICommandSpec.workspaceCommands)
        XCTAssertFalse(CLIOptions.workspaceCommands.contains("completion"))
        XCTAssertFalse(CLIOptions.workspaceCommands.contains("update"))
        for spec in CLICommandSpec.catalog {
            XCTAssertEqual(spec.options.contains("-C"), spec.acceptsWorkspace, spec.name)
            XCTAssertEqual(spec.options.contains("--workspace"), spec.acceptsWorkspace, spec.name)
            // Command valueOptions exclude -C/--workspace so extractWorkspace can peel them off.
            let valueOpts = CLIOptions.valueOptions(for: spec.name)
            XCTAssertFalse(valueOpts.contains("-C"), spec.name)
            XCTAssertFalse(valueOpts.contains("--workspace"), spec.name)
            // Every visible help option appears in the rendered per-command help text.
            let rendered = AgentCLI.commandHelpText(
                for: spec.name, agent: .generic, sourceUpdateEnabled: true, scaffoldingEnabled: true, help: CLIHelp())
            for opt in spec.optionSpecs where opt.showInOptionsHelp {
                XCTAssertTrue(rendered.contains(opt.helpLabel), "Missing \(opt.helpLabel) in '\(spec.name) --help'")
            }
        }

        // Squash short flag -m and alias --base resolve canonically and protect -C values in extractWorkspace.
        let squashSpec = try XCTUnwrap(CLICommandSpec.named("squash"))
        XCTAssertEqual(squashSpec.canonicalName(for: "-m"), "--message")
        XCTAssertEqual(squashSpec.canonicalName(for: "--base"), "--into")
        XCTAssertTrue(CLIOptions.valueOptions(for: "squash").contains("-m"))
        XCTAssertTrue(CLIOptions.valueOptions(for: "squash").contains("--base"))
        XCTAssertTrue(CLIOptions.valueOptions(for: "squash").contains("--identity"))
        let squashExtracted = try CLIOptions.extractWorkspace(from: [
            "squash", "--branch", "feat/x", "-m", "-C", "--identity", "--workspace", "-C", "/tmp/project",
        ])
        XCTAssertEqual(squashExtracted.workspace, "/tmp/project")
        XCTAssertEqual(squashExtracted.remaining, ["squash", "--branch", "feat/x", "-m", "-C", "--identity", "--workspace"])

        // Schedule add synopsis and init scaffolding options derive from the canonical catalog.
        let scheduleSpec = try XCTUnwrap(CLICommandSpec.named("schedule"))
        XCTAssertEqual(scheduleSpec.flagNames(subcommand: "add"), ["--tasks", "--yolo", "--skip-checks"])
        XCTAssertTrue(CLIOptions.valueOptions(for: "schedule").contains("--env-file"))
        XCTAssertTrue(CLIOptions.valueOptions(for: "schedule").contains("--tail"))
        XCTAssertEqual(Scaffolding.optionNames, ["--name", "--directory", "--repository"])
        XCTAssertEqual(CLIOptions.valueOptions(for: "init"), ["--preset", "--name", "--directory", "--repository"])
    }
}
