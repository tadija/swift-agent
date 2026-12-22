import Foundation

extension AgentCLI {
    struct FlowSummaryReport: Codable, Sendable {
        let name: String
        let origin: String
        let summary: String
        let stages: [String]
        let onComplete: FlowFinalAction
        let sourcePath: String?
    }

    static func flowCommand(args: [String], directory: URL, agent: AgentDefinition, runner: Runner) async throws {
        let (format, remaining) = try CLIOptions.extractFormat(from: Array(args.dropFirst()))
        guard remaining.count == 1 else { throw AgentError.message("Use flow list, flow status, or flow NAME") }
        let workspace = try await Workspace.open(at: directory)
        if remaining[0] == "status" {
            let checkpoint = try await runner.flowStatusAsync(at: directory)
            if format == .json {
                print(try CLIOptions.encodeJSON(checkpoint))
                return
            }
            guard let checkpoint else {
                print("No \(agent.name) flows recorded for this workspace.")
                return
            }
            print("Flow: \(checkpoint.flowName) (\(checkpoint.status.rawValue))")
            print("Run ID: \(checkpoint.id)")
            let finalStatus = checkpoint.finalActionCompleted ? "completed" : "pending"
            print(
                "Delivery: \(checkpoint.delivery.rawValue). Final action: \(checkpoint.finalAction.rawValue) (\(finalStatus))")
            if let branch = checkpoint.branch { print("Branch: \(branch)\(checkpoint.base.map { " (base: \($0))" } ?? "")") }
            print("Stages:")
            for stage in checkpoint.stages {
                var details: [String] = []
                if stage.iterations > 0 { details.append("\(stage.iterations) iteration(s)") }
                if let reason = stage.stopReason { details.append(reason.rawValue) }
                let suffix = details.isEmpty ? "" : " (\(details.joined(separator: ", ")))"
                print("  [\(stage.status.rawValue)] \(stage.name)\(suffix)")
            }
            if let commit = checkpoint.squashCommit { print("Squash commit: \(commit)") }
            if let pr = checkpoint.pullRequest { print("Pull request: \(pr)") }
            for archive in checkpoint.archivedFiles { print("Archived: \(archive)") }
            if let detail = checkpoint.detail { print("Detail: \(detail)") }
            if checkpoint.status != .completed {
                print("Resume: \(agent.executableName) run --flow \(checkpoint.flowName) --resume")
            }
            return
        }
        if remaining[0] != "list" {
            guard format == .text else {
                throw AgentError.message("--format json is supported only with flow list or flow status")
            }
            let flow = try Flows.named(remaining[0], workspace: workspace, agent: agent)
            FileHandle.standardError.write(
                Data("Flow: \(flow.name) [\(flow.origin)]\(flow.sourcePath.map { " " + $0 } ?? "")\n".utf8))
            print(try CLIOptions.encodeJSON(flow))
            return
        }
        let discovered = try Flows.discover(workspace: workspace, agent: agent)
        if format == .json {
            let report = discovered.map {
                FlowSummaryReport(
                    name: $0.name, origin: $0.origin, summary: $0.summary, stages: $0.stages.map(\.name),
                    onComplete: $0.onComplete, sourcePath: $0.sourcePath)
            }
            print(try CLIOptions.encodeJSON(report))
        } else {
            for flow in discovered {
                let chain = flow.stages.map(\.name).joined(separator: " -> ")
                let finalNote = flow.onComplete == .none ? "" : " [onComplete: \(flow.onComplete.rawValue)]"
                print("\(flow.name) [\(flow.origin)]: \(flow.summary) (\(chain))\(finalNote)")
            }
        }
    }
}
