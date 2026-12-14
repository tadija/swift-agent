import Foundation

struct Planner {
    static var executionContract: String { TemplateCatalog.bundled.text("planner.execution") }

    static func completionContext(_ configuration: Configuration?, templates: TemplateCatalog = .bundled) -> String {
        guard let criteria = configuration?.mission.completionCriteria else {
            return "Continuous mission: continue working toward the mission; do not claim mission completion."
        }
        return templates.renderKnown("planner.completion", values: ["criteria": criteria])
    }

    static func claimsCompletion(_ response: String, configuration: Configuration) -> Bool {
        guard configuration.mission.completionCriteria != nil else { return false }
        let lines = response.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter {
            !$0.isEmpty
        }
        return lines.last == "SWIFT_AGENT_MISSION_COMPLETE"
    }

    static func summary(from response: String) -> String {
        let first = response.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first {
            !$0.isEmpty && $0 != "SWIFT_AGENT_MISSION_COMPLETE"
        }
        return first ?? "Improve workspace"
    }

    static func commitMessage(from response: String, prefix: String) -> String {
        let lines = response.split(separator: "\n", omittingEmptySubsequences: false)
        let details = lines.dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("- ") }
        let subject = prefix + ": " + summary(from: response)
        return details.isEmpty ? subject : subject + "\n\n" + details.joined(separator: "\n")
    }

    static func prompt(
        mission: String, instructions: String, recent: [Record], configuration: Configuration? = nil,
        templates: TemplateCatalog = .bundled
    ) -> String {
        let history = recent.map {
            "Outcome: \($0.outcome). Task: \(($0.task ?? "none").prefix(400)). Detail: \(($0.detail ?? "none").prefix(200))"
        }.joined(separator: "\n")
        let mode = configuration?.workspace.mode ?? .standard
        let modeContract: String
        switch mode {
        case .standard: modeContract = templates.renderKnown("planner.standard")
        case .io: modeContract = templates.renderKnown("planner.io")
        case .tasks:
            modeContract = templates.renderKnown(
                "planner.tasks", values: ["tasks_path": configuration?.modes.tasks.tasksDir ?? "tasks"])
        }
        let delivery =
            configuration.map {
                $0.workspace.delivery == .local
                    ? "Delivery: local filesystem changes; SwiftAgent does not commit."
                    : "Delivery: Git \($0.git.action.rawValue), handled by SwiftAgent."
            } ?? ""
        return templates.renderKnown(
            "planner.prompt",
            values: [
                "contract": templates.text("planner.execution"), "mode_contract": modeContract, "delivery": delivery,
                "mission": mission, "instructions": instructions, "response": templates.text("planner.response"),
                "completion": completionContext(configuration, templates: templates),
                "paths": recent.flatMap(\.paths).prefix(30).joined(separator: ", "), "history": history,
            ])
    }
}
