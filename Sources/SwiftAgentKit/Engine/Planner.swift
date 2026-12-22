import Foundation

struct Planner {
    static var executionContract: String { TemplateCatalog.bundled.text("planner.execution") }

    static func completionContext(_ configuration: Configuration?, templates: TemplateCatalog = .bundled) -> String {
        guard let criteria = configuration?.mission.completion else {
            return "Continuous mission: continue working toward the mission; do not claim mission completion."
        }
        return templates.renderKnown("planner.completion", values: ["criteria": criteria])
    }

    static func claimsCompletion(_ response: String, configuration: Configuration) -> Bool {
        guard configuration.mission.completion != nil else { return false }
        let lines = response.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter {
            !$0.isEmpty
        }
        guard var last = lines.last else { return false }
        if last.hasSuffix(".") { last = String(last.dropLast()).trimmingCharacters(in: .whitespaces) }
        if last.hasPrefix("**"), last.hasSuffix("**"), last.count > 4 {
            last = String(last.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
        }
        if last.hasPrefix("`"), last.hasSuffix("`"), last.count > 2 {
            last = String(last.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        return last == "SWIFT_AGENT_MISSION_COMPLETE"
    }

    private static let fileURILinkPattern = try! NSRegularExpression(pattern: #"\[([^\]]+)\]\(file://[^)\s]+\)"#)

    private static let progressPreamblePrefixes = [
        "waiting for ", "running ", "building ", "compiling ", "testing ", "checking ", "formatting passed", "formatting and ",
        "build succeeded", "i am ", "i'm ", "i have ", "i've ", "let me ", "now running ", "now building ", "now testing ",
        "reading ", "inspecting ", "verifying ", "root agent idle",
    ]

    /// Replace clickable local `file://` Markdown links with their display label so ephemeral worktree paths
    /// never leak into Git commit messages or summaries.
    static func stripFileURILinks(_ text: String) -> String {
        guard text.contains("](file://") else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return fileURILinkPattern.stringByReplacingMatches(in: text, range: range, withTemplate: "$1")
    }

    private static func isCompletionMarkerLine(_ trimmed: String) -> Bool {
        var value = trimmed
        if value.hasSuffix(".") { value = String(value.dropLast()).trimmingCharacters(in: .whitespaces) }
        if value.hasPrefix("**"), value.hasSuffix("**"), value.count > 4 {
            value = String(value.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
        }
        if value.hasPrefix("`"), value.hasSuffix("`"), value.count > 2 {
            value = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        return value == "SWIFT_AGENT_MISSION_COMPLETE"
    }

    private static func isProgressNarration(_ trimmed: String) -> Bool {
        let lower = trimmed.lowercased()
        if progressPreamblePrefixes.contains(where: { lower.hasPrefix($0) }) { return true }
        if lower.contains("; waiting for ") || lower.contains("waiting for it to finish") || lower.contains("waiting for the ")
        {
            return true
        }
        return false
    }

    /// Select the commit subject line and its bullet details from a harness response, skipping intermediate
    /// progress narration lines when a harness concatenates multiple turns before the final summary.
    private static func extractSummaryAndDetails(from response: String) -> (subject: String?, details: [String]) {
        let normalized = response.replacingOccurrences(of: "\r\n", with: "\n")
        let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let lines = rawLines.filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if isCompletionMarkerLine(trimmed) { return false }
            if trimmed.lowercased().hasPrefix("root agent idle;") { return false }
            return true
        }

        let firstNonEmpty = lines.firstIndex { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let firstNonEmpty else { return (nil, []) }

        // Find contiguous blocks of `- ` bullet lines (handles multi-turn outputs where earlier turns also had bullets).
        var bulletBlocks: [(start: Int, end: Int)] = []
        var idx = firstNonEmpty
        while idx < lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- ") {
                let start = idx
                var end = idx
                while end + 1 < lines.count {
                    let nextTrimmed = lines[end + 1].trimmingCharacters(in: .whitespaces)
                    if nextTrimmed.hasPrefix("- ") {
                        end += 1
                    } else if nextTrimmed.isEmpty {
                        var lookahead = end + 1
                        while lookahead < lines.count, lines[lookahead].trimmingCharacters(in: .whitespaces).isEmpty {
                            lookahead += 1
                        }
                        if lookahead < lines.count, lines[lookahead].trimmingCharacters(in: .whitespaces).hasPrefix("- ") {
                            end = lookahead
                        } else {
                            break
                        }
                    } else {
                        break
                    }
                }
                bulletBlocks.append((start, end))
                idx = end + 1
            } else {
                idx += 1
            }
        }

        if let lastBlock = bulletBlocks.last {
            let searchFloor = bulletBlocks.count >= 2 ? bulletBlocks[bulletBlocks.count - 2].end + 1 : firstNonEmpty
            var headingIdx = lastBlock.start - 1
            while headingIdx >= searchFloor, lines[headingIdx].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                headingIdx -= 1
            }
            if headingIdx >= searchFloor {
                let firstTrimmed = lines[firstNonEmpty].trimmingCharacters(in: .whitespacesAndNewlines)
                let hasAdjacentPriorLine =
                    headingIdx > searchFloor && !lines[headingIdx - 1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let shouldUseHeadingAboveBullets =
                    bulletBlocks.count > 1 || hasAdjacentPriorLine || isProgressNarration(firstTrimmed)
                let chosenIndex = shouldUseHeadingAboveBullets ? headingIdx : firstNonEmpty
                let detailSlice =
                    shouldUseHeadingAboveBullets ? lines[lastBlock.start...lastBlock.end] : lines[(chosenIndex + 1)...]
                let details = detailSlice.map { stripFileURILinks($0.trimmingCharacters(in: .whitespaces)) }.filter {
                    $0.hasPrefix("- ")
                }
                return (lines[chosenIndex], details)
            } else if firstNonEmpty == lastBlock.start {
                let details = lines[(firstNonEmpty + 1)...].map { stripFileURILinks($0.trimmingCharacters(in: .whitespaces)) }
                    .filter { $0.hasPrefix("- ") }
                return (lines[firstNonEmpty], details)
            }
        }

        // No bullet block: skip leading progress narration lines if a final summary line follows them.
        let nonEmptyIndices = lines.indices.filter { !lines[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if nonEmptyIndices.count > 1 {
            let firstTrimmed = lines[nonEmptyIndices[0]].trimmingCharacters(in: .whitespacesAndNewlines)
            if isProgressNarration(firstTrimmed),
                let nonNarration = nonEmptyIndices.last(where: {
                    !isProgressNarration(lines[$0].trimmingCharacters(in: .whitespacesAndNewlines))
                })
            {
                return (lines[nonNarration], [])
            }
        }
        return (lines[firstNonEmpty], [])
    }

    static func sanitizeSubject(_ raw: String, prefix: String? = nil) -> String {
        var text = stripFileURILinks(raw).trimmingCharacters(in: .whitespacesAndNewlines)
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
        let extracted = extractSummaryAndDetails(from: response)
        return extracted.subject.map { sanitizeSubject($0, prefix: prefix) } ?? "Improve workspace"
    }

    static func commitMessage(from response: String, prefix: String, harness: String? = nil) -> String {
        let extracted = extractSummaryAndDetails(from: response)
        let subjectText = extracted.subject.map { sanitizeSubject($0, prefix: prefix) } ?? "Improve workspace"
        let details = extracted.details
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

    static let maxFailureFeedbackChars = 3072

    static func failureFeedback(for record: Record, maxChars: Int = maxFailureFeedbackChars) -> String? {
        guard !record.succeeded else { return nil }
        var sections: [String] = []
        let failedChecks = record.checks.filter { $0.status != 0 }
        let failedBaseline = record.baselineChecks.filter { $0.status != 0 }
        let activeFailures =
            !failedChecks.isEmpty ? (label: "verification", checks: failedChecks) : (label: "baseline", checks: failedBaseline)
        if !activeFailures.checks.isEmpty {
            let perCheckLimit = min(1500, max(120, (maxChars / activeFailures.checks.count) - 80))
            let formatted = activeFailures.checks.map { check in
                let tail = check.output.trimmingCharacters(in: .whitespacesAndNewlines)
                let snippet = tail.count > perCheckLimit ? "…\n" + String(tail.suffix(perCheckLimit)) : tail
                return "Failed \(activeFailures.label) `\(check.command)` (exit \(check.status)):\n\(snippet)"
            }.joined(separator: "\n\n")
            sections.append(formatted)
        }
        if let review = record.review, review.outcome != "accepted" {
            sections.append("Reviewer [\(review.harness)] (\(review.outcome)): \(review.reason)")
        } else if let detail = record.detail, detail.count > 200 {
            sections.append("Failure detail: \(detail)")
        }
        guard !sections.isEmpty else { return nil }
        let combined = sections.joined(separator: "\n\n")
        if combined.count <= maxChars { return combined }
        return String(combined.prefix(maxChars)) + "\n[failure feedback truncated]"
    }

    static func prompt(
        mission: String, instructions: String, recent: [Record], configuration: Configuration? = nil,
        templates: TemplateCatalog = .bundled
    ) -> String {
        var history = recent.map {
            "Outcome: \($0.outcome). Task: \(($0.task ?? "none").prefix(400)). Detail: \(($0.detail ?? "none").prefix(200))"
        }.joined(separator: "\n")
        if let latest = recent.first, let feedback = failureFeedback(for: latest) {
            history += "\n\nLatest failure diagnostics (address these directly):\n" + feedback
        }
        let mode = configuration?.workspace.mode ?? .standard
        var modeContract: String
        switch mode {
        case .standard: modeContract = templates.renderKnown("planner.standard")
        case .io: modeContract = templates.renderKnown("planner.io")
        }
        if configuration?.tasks.enabled == true {
            modeContract +=
                "\n\n" + templates.renderKnown("planner.tasks", values: ["tasks_path": configuration?.tasks.dir ?? "tasks"])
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
