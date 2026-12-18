import Foundation

public struct ReviewResult: Codable, Sendable {
    public let harness: String
    public let outcome: String
    public let reason: String
}

extension Harnesses {
    /// Extract `--model NAME`, `--model=NAME`, or `-m NAME` from `harnessArgs["reviewer"]` for native HTTP providers.
    static func parseNativeReviewerModel(from args: [String]) throws -> String? {
        var model: String?
        var index = 0
        while index < args.count {
            let token = args[index]
            if token == "--model" || token == "-m" {
                guard index + 1 < args.count else {
                    throw AgentError.message("harnessArgs.reviewer option \(token) requires a model name")
                }
                let value = args[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { throw AgentError.message("harnessArgs.reviewer model must not be empty") }
                model = value
                index += 2
            } else if token.hasPrefix("--model=") {
                let value = String(token.dropFirst("--model=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { throw AgentError.message("harnessArgs.reviewer model must not be empty") }
                model = value
                index += 1
            } else {
                throw AgentError.message(
                    "Unsupported harnessArgs.reviewer option '\(token)' for native HTTP provider; only --model/-m is supported")
            }
        }
        return model
    }

    private static func stripModelFlag(from args: [String]) -> [String] {
        var result: [String] = []
        var index = 0
        while index < args.count {
            let token = args[index]
            if token == "--model" || token == "-m" {
                index += min(2, args.count - index)
            } else if token.hasPrefix("--model=") {
                index += 1
            } else {
                result.append(token)
                index += 1
            }
        }
        return result
    }

    private static func containsModelFlag(_ args: [String]) -> Bool {
        args.contains { $0 == "--model" || $0 == "-m" || $0.hasPrefix("--model=") }
    }

    public static func selectReviewer(configuration: Configuration, directory: URL) async throws -> (any HarnessAdapter)? {
        guard let name = configuration.reviewer else { return nil }
        var single = configuration
        single.executor = [name]
        let reviewerExtra = configuration.harnessArgs["reviewer"] ?? []
        if !reviewerExtra.isEmpty {
            switch name {
            case "ollama":
                if let model = try parseNativeReviewerModel(from: reviewerExtra) { single.providers.ollama.model = model }
            case "openai":
                if let model = try parseNativeReviewerModel(from: reviewerExtra) { single.providers.openai.model = model }
            case "anthropic":
                if let model = try parseNativeReviewerModel(from: reviewerExtra) { single.providers.anthropic.model = model }
            case "gemini":
                if let model = try parseNativeReviewerModel(from: reviewerExtra) { single.providers.gemini.model = model }
            default:
                if var customCommand = single.tools[name] {
                    let insertIndex =
                        customCommand.firstIndex(where: {
                            $0.contains("{prompt}") || $0.contains("{prompt_file}") || $0 == "{stdin}"
                        }) ?? customCommand.count
                    customCommand.insert(contentsOf: reviewerExtra, at: insertIndex)
                    single.tools[name] = customCommand
                } else {
                    var base = single.harnessArgs[name] ?? []
                    if containsModelFlag(reviewerExtra) { base = stripModelFlag(from: base) }
                    single.harnessArgs[name] = base + reviewerExtra
                }
            }
        }
        return try await select(configuration: single, directory: directory)
    }
}

extension Runner {
    struct ReviewVerdict: Decodable {
        let accepted: Bool
        let reason: String
    }

    /// Decode a JSON verdict directly, inside Markdown code fences, or embedded in surrounding prose.
    static func decodeVerdict(from text: String) throws -> ReviewVerdict {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = try? JSONDecoder().decode(ReviewVerdict.self, from: Data(trimmed.utf8)) { return direct }
        for block in fencedBlocks(in: trimmed) {
            if let verdict = try? JSONDecoder().decode(ReviewVerdict.self, from: Data(block.utf8)) { return verdict }
        }
        var lastError: Error?
        for candidate in jsonObjects(in: trimmed).reversed() {
            do { return try JSONDecoder().decode(ReviewVerdict.self, from: Data(candidate.utf8)) } catch { lastError = error }
        }
        throw lastError ?? AgentError.message("Reviewer did not return a JSON verdict")
    }

    private static func fencedBlocks(in text: String) -> [String] {
        var blocks: [String] = []
        var active: [String]?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if let lines = active {
                    blocks.append(lines.joined(separator: "\n"))
                    active = nil
                } else {
                    active = []
                }
            } else if active != nil {
                active?.append(line)
            }
        }
        return blocks
    }

    private static func jsonObjects(in text: String) -> [String] {
        var results: [String] = []
        var depth = 0
        var start: String.Index?
        var inString = false
        var escaped = false
        for index in text.indices {
            let character = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
                continue
            }
            if character == "\"" {
                inString = true
            } else if character == "{" {
                if depth == 0 { start = index }
                depth += 1
            } else if character == "}", depth > 0 {
                depth -= 1
                if depth == 0, let begin = start {
                    results.append(String(text[begin...index]))
                    start = nil
                }
            }
        }
        return results
    }

    func review(
        _ reviewer: any HarnessAdapter, record: inout Record, mission: String, workspace: URL, staging: URL,
        configuration: Configuration, sourceRoot: URL, changes: String, deadline: TimeInterval, observer: RunObserver
    ) async throws {
        let directory = staging.appendingPathComponent("review-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try WorkspaceFiles.copyForReview(workspace, to: directory)
            if configuration.workspace.mode == .io {
                let input = sourceRoot.appendingPathComponent(configuration.modes.io.inputDir)
                try WorkspaceFiles.validatePath(input, within: sourceRoot)
                let target = directory.appendingPathComponent(configuration.modes.io.inputDir)
                if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
                try FileManager.default.createDirectory(
                    at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try WorkspaceFiles.copy(input, to: target)
            }
            var reviewCache: WorkspaceFiles.InventoryCache? = WorkspaceFiles.InventoryCache()
            let before = try WorkspaceFiles.inventory(directory, excludingMetadata: false, cache: &reviewCache)
            let checks = record.checks.map { "\($0.command): exit \($0.status)\n\($0.output.suffix(8000))" }.joined(
                separator: "\n")
            let prompt = agent.templates.renderKnown(
                "reviewer.prompt",
                values: [
                    "mission": mission, "instructions": configuration.instructions, "delivery": record.delivery.rawValue,
                    "mode": record.mode.rawValue, "input_path": configuration.modes.io.inputDir,
                    "output_path": configuration.modes.io.outputDir, "harness": record.harness,
                    "task_path": record.taskPath ?? "none", "executor_report": record.task ?? "none", "changes": changes,
                    "checks": checks,
                ])
            let response = try await reviewer.run(
                prompt: prompt, cwd: directory, timeout: ExecutionContext.remaining(until: deadline))
            _ = try ExecutionContext.remaining(until: deadline)
            guard !response.timedOut else { throw AgentError.timedOut }
            guard response.status == 0 else { throw AgentError.message("Reviewer exited \(response.status)") }
            guard try WorkspaceFiles.inventory(directory, excludingMetadata: false, cache: &reviewCache) == before else {
                throw AgentError.message("Reviewer modified its evaluation workspace")
            }
            let verdict = try Self.decodeVerdict(from: response.stdout)
            guard !verdict.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentError.message("Reviewer supplied no reasoning")
            }
            record.review = ReviewResult(
                harness: reviewer.name, outcome: verdict.accepted ? "accepted" : "rejected",
                reason: String(verdict.reason.prefix(8192)))
            observer.emit(.reviewFinished, record: record, outcome: record.review?.outcome)
            if !verdict.accepted {
                record.outcome = .reviewRejected
                throw AgentError.message("Independent review rejected the candidate: " + verdict.reason)
            }
        } catch {
            if record.review == nil {
                let reason = String(describing: error)
                record.review = ReviewResult(harness: reviewer.name, outcome: "failed", reason: String(reason.prefix(8192)))
                switch error {
                case AgentError.cancelled: record.outcome = .cancelled
                case AgentError.timedOut: record.outcome = .timedOut
                default: record.outcome = .reviewFailed
                }
                observer.emit(.reviewFinished, record: record, outcome: "failed")
            }
            throw error
        }
    }
}
