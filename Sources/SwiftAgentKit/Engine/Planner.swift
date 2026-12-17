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

    static func sanitizeSubject(_ raw: String, prefix: String? = nil) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasPrefix("#") { text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces) }
        if text.hasPrefix("**"), text.hasSuffix("**"), text.count > 4 {
            text = String(text.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
        } else if text.hasPrefix("`"), text.hasSuffix("`"), text.count > 2 {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        if let prefix, !prefix.isEmpty {
            let duplicatePrefix = prefix.lowercased() + ":"
            if text.lowercased().hasPrefix(duplicatePrefix) {
                text = String(text.dropFirst(duplicatePrefix.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if text.count > 100 { text = String(text.prefix(100)).trimmingCharacters(in: .whitespaces) }
        return text.isEmpty ? "Improve workspace" : text
    }

    static func summary(from response: String, prefix: String? = nil) -> String {
        let first = response.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first {
            !$0.isEmpty && $0 != "SWIFT_AGENT_MISSION_COMPLETE"
        }
        return first.map { sanitizeSubject($0, prefix: prefix) } ?? "Improve workspace"
    }

    static func commitMessage(from response: String, prefix: String, harness: String? = nil) -> String {
        let lines = response.split(separator: "\n", omittingEmptySubsequences: false)
        let subjectIndex = lines.firstIndex {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && trimmed != "SWIFT_AGENT_MISSION_COMPLETE"
        }
        let subjectText = subjectIndex.map { sanitizeSubject(String(lines[$0]), prefix: prefix) } ?? "Improve workspace"
        let tail = subjectIndex.map { lines.dropFirst(lines.distance(from: lines.startIndex, to: $0) + 1) } ?? []
        let details = tail.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("- ") }
        let suffix: String
        if let harness, !harness.isEmpty {
            let tag = "[\(harness)]"
            suffix = subjectText.lowercased().hasSuffix(tag.lowercased()) ? "" : " " + tag
        } else {
            suffix = ""
        }
        let subject = prefix + ": " + subjectText + suffix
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
