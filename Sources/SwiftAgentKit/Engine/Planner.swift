import Foundation

struct Planner {
    static var executionContract: String { TemplateCatalog.bundled.text("planner.execution") }

    static func completionContext(_ configuration: Configuration?, templates: TemplateCatalog = .bundled) -> String {
        guard let criteria = configuration?.completionCriteria else {
            return "Continuous mission: continue working toward the mission; do not claim mission completion."
        }
        return templates.renderKnown("planner.completion", values: ["criteria": criteria])
    }

    static func claimsCompletion(_ response: String, configuration: Configuration) -> Bool {
        configuration.completionCriteria != nil
            && response.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").last
                == "SWIFT_AGENT_MISSION_COMPLETE"
    }

    static func prompt(
        mission: String, instructions: String, recent: [Record], configuration: Configuration? = nil,
        templates: TemplateCatalog = .bundled
    ) -> String {
        let history = recent.map {
            "Outcome: \($0.outcome). Task: \(($0.task ?? "none").prefix(400)). Detail: \(($0.detail ?? "none").prefix(200))"
        }.joined(separator: "\n")
        let mode = configuration?.mode ?? .standard
        let modeContract: String
        switch mode {
        case .standard: modeContract = templates.renderKnown("planner.standard")
        case .io: modeContract = templates.renderKnown("planner.io")
        case .tasks:
            modeContract = templates.renderKnown("planner.tasks", values: ["tasks_path": configuration?.tasksPath ?? "tasks"])
        }
        let delivery =
            configuration.map {
                $0.delivery == .local
                    ? "Delivery: local filesystem changes; SwiftAgent does not commit."
                    : "Delivery: Git \($0.gitAction.rawValue), handled by SwiftAgent."
            } ?? ""
        return templates.renderKnown(
            "planner.prompt",
            values: [
                "contract": templates.text("planner.execution"), "mode_contract": modeContract, "delivery": delivery,
                "mission": mission, "instructions": instructions,
                "completion": completionContext(configuration, templates: templates),
                "paths": recent.flatMap(\.paths).prefix(30).joined(separator: ", "), "history": history,
            ])
    }
}
