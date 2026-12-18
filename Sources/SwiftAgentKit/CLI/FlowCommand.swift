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

    static func flowCommand(args: [String], directory: URL, agent: AgentDefinition) async throws {
        let (format, remaining) = try CLIOptions.extractFormat(from: Array(args.dropFirst()))
        guard remaining.count == 1 else { throw AgentError.message("Use flow list or flow NAME") }
        let workspace = try await Workspace.open(at: directory)
        if remaining[0] != "list" {
            guard format == .text else { throw AgentError.message("--format json is supported only with flow list") }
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
