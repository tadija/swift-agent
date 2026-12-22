import Foundation

/// Final branch delivery action executed after every stage of a flow completes successfully.
public enum FlowFinalAction: String, Codable, Sendable, CaseIterable {
    case none
    case squash
    case push
    case pr
}

/// One bounded stage inside a multi-stage `Flow`.
public struct FlowStage: Codable, Sendable, Equatable {
    public var name: String
    public var mission: String?
    public var prompt: String?
    public var instructions: String?
    public var completion: String?
    public var mode: ExecutionMode?
    public var tasks: Bool
    public var maxIterations: Int
    public var harness: [String]?
    public var reviewer: String?
    public var skipChecks: Bool?
    public var allowIncomplete: Bool

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case name, mission, prompt, instructions, completion, mode, tasks, maxIterations, harness, reviewer, skipChecks,
            allowIncomplete
    }

    public init(
        name: String, mission: String? = nil, prompt: String? = nil, instructions: String? = nil, completion: String? = nil,
        mode: ExecutionMode? = nil, tasks: Bool = false, maxIterations: Int = 1, harness: [String]? = nil,
        reviewer: String? = nil, skipChecks: Bool? = nil, allowIncomplete: Bool = false
    ) {
        self.name = name
        self.mission = mission
        self.prompt = prompt
        self.instructions = instructions
        self.completion = completion
        self.mode = mode
        self.tasks = tasks
        self.maxIterations = maxIterations
        self.harness = harness
        self.reviewer = reviewer
        self.skipChecks = skipChecks
        self.allowIncomplete = allowIncomplete
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(in: decoder, allowed: CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decode(String.self, forKey: .name)
        mission = try values.decodeIfPresent(String.self, forKey: .mission)
        prompt = try values.decodeIfPresent(String.self, forKey: .prompt)
        instructions = try values.decodeIfPresent(String.self, forKey: .instructions)
        completion = try values.decodeIfPresent(String.self, forKey: .completion)
        mode = try values.decodeIfPresent(ExecutionMode.self, forKey: .mode)
        tasks = try values.decodeIfPresent(Bool.self, forKey: .tasks) ?? false
        maxIterations = try values.decodeIfPresent(Int.self, forKey: .maxIterations) ?? 1
        if values.contains(.harness) {
            if try values.decodeNil(forKey: .harness) {
                harness = nil
            } else if let single = try? values.decode(String.self, forKey: .harness) {
                harness = [single]
            } else {
                harness = try values.decode([String].self, forKey: .harness)
            }
        } else {
            harness = nil
        }
        reviewer = try values.decodeIfPresent(String.self, forKey: .reviewer)
        skipChecks = try values.decodeIfPresent(Bool.self, forKey: .skipChecks)
        allowIncomplete = try values.decodeIfPresent(Bool.self, forKey: .allowIncomplete) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(mission, forKey: .mission)
        try container.encodeIfPresent(prompt, forKey: .prompt)
        try container.encodeIfPresent(instructions, forKey: .instructions)
        try container.encodeIfPresent(completion, forKey: .completion)
        try container.encodeIfPresent(mode, forKey: .mode)
        if tasks { try container.encode(tasks, forKey: .tasks) }
        try container.encode(maxIterations, forKey: .maxIterations)
        if let harness {
            if harness.count == 1 {
                try container.encode(harness[0], forKey: .harness)
            } else {
                try container.encode(harness, forKey: .harness)
            }
        }
        try container.encodeIfPresent(reviewer, forKey: .reviewer)
        try container.encodeIfPresent(skipChecks, forKey: .skipChecks)
        if allowIncomplete { try container.encode(allowIncomplete, forKey: .allowIncomplete) }
    }

    func validate() throws {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw AgentError.message("Flow stage name must not be empty") }
        guard (1...200).contains(maxIterations) else {
            throw AgentError.message("Flow stage '\(name)' maxIterations must be between 1 and 200")
        }
        if let mission, let prompt, !mission.isEmpty, !prompt.isEmpty {
            throw AgentError.message("Flow stage '\(name)' must specify either mission or prompt, not both")
        }
        if let mission { try Missions.validateName(mission) }
        if let prompt, prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AgentError.message("Flow stage '\(name)' prompt must not be empty")
        }
        if mission == nil && prompt == nil && !tasks {
            throw AgentError.message("Flow stage '\(name)' must specify a mission, inline prompt, or tasks: true")
        }
        if let completion, completion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AgentError.message("Flow stage '\(name)' completion must not be empty")
        }
        if let harness,
            harness.isEmpty || harness.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        {
            throw AgentError.message("Flow stage '\(name)' harness must contain nonempty names")
        }
    }
}

/// A named, multi-stage automation pipeline with optional final Git delivery (such as squash-merging onto a base branch).
public struct Flow: Codable, Sendable, Equatable {
    public var name: String
    public var summary: String
    public var stages: [FlowStage]
    public var delivery: Delivery?
    public var onComplete: FlowFinalAction
    public var deleteBranchOnSquash: Bool
    public var origin: String
    public var sourcePath: String?

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case name, summary, stages, delivery, onComplete, deleteBranchOnSquash
    }

    public init(
        name: String, summary: String, stages: [FlowStage], delivery: Delivery? = nil, onComplete: FlowFinalAction = .none,
        deleteBranchOnSquash: Bool = false, origin: String = "bundled", sourcePath: String? = nil
    ) {
        self.name = name
        self.summary = summary
        self.stages = stages
        self.delivery = delivery
        self.onComplete = onComplete
        self.deleteBranchOnSquash = deleteBranchOnSquash
        self.origin = origin
        self.sourcePath = sourcePath
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownConfigurationKeys(
            in: decoder, allowed: CodingKeys.self, extraAllowed: [DocumentSchemaKey.schema.rawValue])
        try validateOptionalSchemaKey(in: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? ""
        summary = try values.decodeIfPresent(String.self, forKey: .summary) ?? ""
        stages = try values.decode([FlowStage].self, forKey: .stages)
        delivery = try values.decodeIfPresent(Delivery.self, forKey: .delivery)
        onComplete = try values.decodeIfPresent(FlowFinalAction.self, forKey: .onComplete) ?? .none
        deleteBranchOnSquash = try values.decodeIfPresent(Bool.self, forKey: .deleteBranchOnSquash) ?? false
        origin = "file"
        sourcePath = nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(summary, forKey: .summary)
        try container.encodeIfPresent(delivery, forKey: .delivery)
        try container.encode(onComplete, forKey: .onComplete)
        if deleteBranchOnSquash { try container.encode(deleteBranchOnSquash, forKey: .deleteBranchOnSquash) }
        try container.encode(stages, forKey: .stages)
    }

    public func validate() throws {
        try Flows.validateName(name)
        guard !stages.isEmpty else { throw AgentError.message("Flow '\(name)' must define at least one stage") }
        var seen: Set<String> = []
        for stage in stages {
            try stage.validate()
            guard seen.insert(stage.name).inserted else {
                throw AgentError.message("Flow '\(name)' contains duplicate stage name '\(stage.name)'")
            }
        }
    }
}

/// Discovery and bundled definitions for multi-stage flows.
public enum Flows {
    /// Default iteration budget for the primary implementation/build stage in bundled flows.
    public static let defaultWorkStageMaxIterations = 25

    public static var bundled: [Flow] { [auditFlow, planAndBuildFlow] }

    static func effectiveMaxIterations(for stage: FlowStage, override: Int?) -> Int {
        guard let override else { return stage.maxIterations }
        return stage.allowIncomplete ? min(stage.maxIterations, override) : override
    }

    private static var auditFlow: Flow {
        Flow(
            name: "audit", summary: "Audit project in AUDIT.md, execute roadmap, refine weak points, clean up, and squash",
            stages: [
                FlowStage(name: "assess", mission: "audit", mode: .standard, maxIterations: 1, allowIncomplete: true),
                FlowStage(
                    name: "implement",
                    prompt: """
                        # Implement audit roadmap
                        Read `AUDIT.md` in the repository root and implement its unchecked `- [ ]` roadmap items step by step.
                        On each iteration, pick the next unchecked `- [ ]` item (or tightly cohesive group), implement it cleanly with tests and docs as needed, verify everything passes, and mark completed items `- [x]` in `AUDIT.md` with brief notes.
                        Only once every roadmap item in `AUDIT.md` is checked `- [x]`, end your final response with the standalone line SWIFT_AGENT_MISSION_COMPLETE.
                        """, completion: "Every roadmap item in AUDIT.md is implemented, verified, and marked [x].",
                    maxIterations: defaultWorkStageMaxIterations),
                FlowStage(
                    name: "refine",
                    prompt: """
                        # Refinement pass and weak-point audit
                        Perform a thorough refinement pass across the repository and double-check that every weak point listed in `AUDIT.md` has been resolved.
                        Fix any remaining rough edges, missing tests, or documentation/schema drift, and append a `## Refinement Pass` section to `AUDIT.md` with `- [x]` items confirming resolution.
                        Once all weak points are verified resolved, end your final response with the standalone line SWIFT_AGENT_MISSION_COMPLETE.
                        """,
                    completion:
                        "All weak points in AUDIT.md have been verified as resolved and recorded under ## Refinement Pass.",
                    maxIterations: 3, allowIncomplete: true),
                FlowStage(
                    name: "finalize",
                    prompt: """
                        # Confirm audit and clean up
                        Confirm that formatting, tests, and documentation are clean and every weak point in `AUDIT.md` is resolved.
                        Remove `AUDIT.md` from the repository root (SwiftAgent automatically archives the final copy outside Git before deletion).
                        Summarize the finished work concisely and end your final response with the standalone line SWIFT_AGENT_MISSION_COMPLETE.
                        """, completion: "AUDIT.md has been removed from the repository root and verification passes.",
                    maxIterations: 2),
            ], delivery: .git, onComplete: .squash, origin: "bundled")
    }

    private static var planAndBuildFlow: Flow {
        Flow(
            name: "plan-and-build",
            summary: "Turn an idea (--instructions) into ordered tasks, execute the queue, and squash onto base",
            stages: [
                FlowStage(name: "plan", mission: "planning", mode: .standard, maxIterations: 2),
                FlowStage(name: "build", tasks: true, maxIterations: defaultWorkStageMaxIterations),
            ], delivery: .git, onComplete: .squash, origin: "bundled")
    }

    static func validateName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\"),
            !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw AgentError.message("Flow names must be nonempty filenames without path separators") }
    }

    /// Load and validate a flow JSON/JSONC file.
    public static func load(at url: URL, origin: String = "file") throws -> Flow {
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw AgentError.message("Cannot read flow at \(url.path): \(error)") }
        let cleaned = Configuration.stripJSONComments(data)
        var flow: Flow
        do { flow = try JSONDecoder().decode(Flow.self, from: cleaned) } catch {
            throw AgentError.message("Invalid flow at \(url.path): \(error)")
        }
        if flow.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            flow.name = url.deletingPathExtension().lastPathComponent
        }
        if flow.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            flow.summary = "\(flow.stages.count) stage(s) (\(flow.stages.map(\.name).joined(separator: " -> ")))"
        }
        flow.origin = origin
        flow.sourcePath = url.path
        try flow.validate()
        return flow
    }

    /// Effective library with workspace (`flows/`) > user (`~/.config/swag/flows/`) > bundled precedence.
    public static func discover(
        workspace: Workspace, agent: AgentDefinition = .generic, userDirectory: URL? = nil
    ) throws -> [Flow] {
        let user = userDirectory ?? Configuration.directory(for: agent).appendingPathComponent("flows")
        let local = try WorkspaceFiles.conventionalDirectory("flows", in: workspace.root)
        var library = Dictionary(uniqueKeysWithValues: bundled.map { ($0.name, $0) })
        for (directory, origin) in [(user, "user"), (local, "workspace")] {
            guard FileManager.default.fileExists(atPath: directory.path) else { continue }
            for url in try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
            ).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where url.pathExtension == "json" {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                let flow = try load(at: url, origin: origin)
                library[flow.name] = flow
            }
        }
        return library.values.sorted { $0.name < $1.name }
    }

    public static func named(
        _ name: String, workspace: Workspace, agent: AgentDefinition = .generic, userDirectory: URL? = nil
    ) throws -> Flow {
        try validateName(name)
        guard
            let flow = try discover(workspace: workspace, agent: agent, userDirectory: userDirectory).first(where: {
                $0.name == name
            })
        else { throw AgentError.message("Unknown flow: \(name). Use flow list to list available flows.") }
        return flow
    }
}

/// Persisted progress for one stage inside a `FlowCheckpoint`.
public struct FlowStageCheckpoint: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable, Equatable {
        case pending
        case running
        case completed
        case failed
    }

    public let name: String
    public var status: Status
    public var iterations: Int
    public var stopReason: RunStopReason?
    public var lastRecordID: String?
    public var started: Date?
    public var finished: Date?

    public init(
        name: String, status: Status = .pending, iterations: Int = 0, stopReason: RunStopReason? = nil,
        lastRecordID: String? = nil, started: Date? = nil, finished: Date? = nil
    ) {
        self.name = name
        self.status = status
        self.iterations = iterations
        self.stopReason = stopReason
        self.lastRecordID = lastRecordID
        self.started = started
        self.finished = finished
    }
}

/// Persisted lightweight checkpoint for a multi-stage `Flow` execution.
public struct FlowCheckpoint: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable, Equatable {
        case running
        case stopped
        case completed
    }

    public let id: String
    public let flowName: String
    public let sourcePath: String?
    public let delivery: Delivery
    public var finalAction: FlowFinalAction
    public let branch: String?
    public let base: String?
    public var status: Status
    public var currentStageIndex: Int?
    public var currentStageName: String?
    public var stages: [FlowStageCheckpoint]
    public var finalActionCompleted: Bool
    public var squashCommit: String?
    public var pullRequest: String?
    public var archivedFiles: [String]
    public var detail: String?
    public let started: Date
    public var updated: Date
    public var finished: Date?

    public init(
        id: String, flowName: String, sourcePath: String? = nil, delivery: Delivery, finalAction: FlowFinalAction,
        branch: String? = nil, base: String? = nil, status: Status = .running, currentStageIndex: Int? = nil,
        currentStageName: String? = nil, stages: [FlowStageCheckpoint], finalActionCompleted: Bool = false,
        squashCommit: String? = nil, pullRequest: String? = nil, archivedFiles: [String] = [], detail: String? = nil,
        started: Date = Date(), updated: Date = Date(), finished: Date? = nil
    ) {
        self.id = id
        self.flowName = flowName
        self.sourcePath = sourcePath
        self.delivery = delivery
        self.finalAction = finalAction
        self.branch = branch
        self.base = base
        self.status = status
        self.currentStageIndex = currentStageIndex
        self.currentStageName = currentStageName
        self.stages = stages
        self.finalActionCompleted = finalActionCompleted
        self.squashCommit = squashCommit
        self.pullRequest = pullRequest
        self.archivedFiles = archivedFiles
        self.detail = detail
        self.started = started
        self.updated = updated
        self.finished = finished
    }
}

/// Outcome of one executed stage inside a `FlowRunResult`.
public struct FlowStageResult: Sendable {
    public let name: String
    public let result: RunResult
    public let succeeded: Bool

    public init(name: String, result: RunResult, succeeded: Bool) {
        self.name = name
        self.result = result
        self.succeeded = succeeded
    }
}

/// Request options for running a multi-stage `Flow`.
public struct FlowRunRequest: Sendable {
    public var directory: URL
    public var flow: Flow
    public var configuration: Configuration?
    public var dataDirectory: URL?
    public var deadline: Date?
    public var force: Bool
    public var skipChecks: Bool
    public var yolo: Bool
    public var verbose: Bool
    public var finalActionOverride: FlowFinalAction?
    public var deleteBranchOnSquash: Bool?
    public var resume: Bool
    public var stage: String?

    public init(
        directory: URL, flow: Flow, configuration: Configuration? = nil, dataDirectory: URL? = nil, deadline: Date? = nil,
        force: Bool = false, skipChecks: Bool = false, yolo: Bool = false, verbose: Bool = false,
        finalActionOverride: FlowFinalAction? = nil, deleteBranchOnSquash: Bool? = nil, resume: Bool = false,
        stage: String? = nil
    ) {
        self.directory = directory
        self.flow = flow
        self.configuration = configuration
        self.dataDirectory = dataDirectory
        self.deadline = deadline
        self.force = force
        self.skipChecks = skipChecks
        self.yolo = yolo
        self.verbose = verbose
        self.finalActionOverride = finalActionOverride
        self.deleteBranchOnSquash = deleteBranchOnSquash
        self.resume = resume
        self.stage = stage
    }
}

/// Aggregate result of executing a multi-stage `Flow`.
public struct FlowRunResult: Sendable {
    public let flowName: String
    public let stages: [FlowStageResult]
    public let squashResult: SquashResult?
    public let pullRequest: String?
    public let archivedFiles: [String]
    public let succeeded: Bool
    public let checkpoint: FlowCheckpoint?

    public init(
        flowName: String, stages: [FlowStageResult], squashResult: SquashResult? = nil, pullRequest: String? = nil,
        archivedFiles: [String] = [], succeeded: Bool, checkpoint: FlowCheckpoint? = nil
    ) {
        self.flowName = flowName
        self.stages = stages
        self.squashResult = squashResult
        self.pullRequest = pullRequest
        self.archivedFiles = archivedFiles
        self.succeeded = succeeded
        self.checkpoint = checkpoint
    }
}

extension Runner {
    /// Execute a multi-stage `Flow` sequentially while holding a single continuous repository lock across every
    /// stage and final delivery action, persisting lightweight stage checkpoints for status reporting and `--resume`.
    public func executeFlow(
        _ request: FlowRunRequest, harnesses: [any HarnessAdapter]? = nil, reviewer: (any HarnessAdapter)? = nil,
        onEvent: @escaping (ExecutionEvent) -> Void = { _ in }, onStageStart: (FlowStage, Int, Int) -> Void = { _, _, _ in },
        onProgress: @escaping (String) -> Void = { _ in }, onOutput: (@Sendable (String) -> Void)? = nil,
        onIteration: (Record) -> Void = { _ in }
    ) async throws -> FlowRunResult {
        try request.flow.validate()
        if request.resume && request.stage != nil { throw AgentError.message("Choose either --resume or --stage, not both") }
        let repo = try await Workspace.open(at: request.directory)
        var baseConfig = try request.configuration ?? Configuration.load(workspace: repo, agent: agent)

        let flowLock = try RepositoryLock(at: repo.commonDirectory.appendingPathComponent(agent.executableName + ".lock"))
        defer { flowLock.release() }
        let store = try await StateStore.openAsync(repository: repo, dataDirectory: request.dataDirectory, agent: agent)

        let finalAction: FlowFinalAction
        var sharedBranch: String?
        var sharedBase: String?
        var checkpoint: FlowCheckpoint
        var archivedFiles: [String] = []

        if request.resume {
            guard var saved = try store.flowCheckpoint else {
                throw AgentError.message("No flow checkpoint found to resume for '\(request.flow.name)'")
            }
            guard saved.flowName == request.flow.name else {
                throw AgentError.message(
                    "Saved flow checkpoint is for '\(saved.flowName)', not '\(request.flow.name)'. Resume '\(saved.flowName)' or start '\(request.flow.name)' without --resume."
                )
            }
            guard saved.status != .completed else {
                throw AgentError.message(
                    "Flow '\(request.flow.name)' already completed; run without --resume to start a new run")
            }
            guard saved.stages.map(\.name) == request.flow.stages.map(\.name) else {
                throw AgentError.message(
                    "Flow '\(request.flow.name)' stages changed since checkpoint was saved; run without --resume to start a fresh run"
                )
            }
            finalAction = request.finalActionOverride ?? saved.finalAction
            if finalAction != .none && !repo.isGit {
                throw AgentError.message("Flow final action '\(finalAction.rawValue)' requires a Git repository")
            }
            if finalAction != .none && saved.delivery != .git {
                throw AgentError.message(
                    "Cannot apply Git final action '\(finalAction.rawValue)' when resuming a local-delivery flow")
            }
            baseConfig.workspace.delivery = saved.delivery
            if let savedBranch = saved.branch {
                if let requestedBranch = baseConfig.git.branch, requestedBranch != savedBranch {
                    throw AgentError.message(
                        "Flow checkpoint uses branch '\(savedBranch)', which conflicts with requested branch '\(requestedBranch)'"
                    )
                }
                sharedBranch = savedBranch
            } else {
                sharedBranch = baseConfig.git.branch
            }
            if let savedBase = saved.base {
                if let requestedBase = baseConfig.git.base, requestedBase != savedBase {
                    throw AgentError.message(
                        "Flow checkpoint uses base '\(savedBase)', which conflicts with requested base '\(requestedBase)'")
                }
                sharedBase = savedBase
            } else {
                sharedBase = baseConfig.git.base
            }
            if baseConfig.workspace.delivery == .git && repo.isGit {
                if [.squash, .pr].contains(finalAction) {
                    let resolvedBase: String
                    if let configuredBase = sharedBase {
                        resolvedBase = configuredBase
                    } else {
                        resolvedBase = try await repo.currentBranchAsync()
                    }
                    _ = try await repo.gitAsync(["check-ref-format", "--branch", resolvedBase])
                    sharedBase = resolvedBase
                    guard let workingBranch = sharedBranch, workingBranch != resolvedBase else {
                        throw AgentError.message(
                            "Flow working branch (\(sharedBranch ?? "")) must differ from base (\(resolvedBase))")
                    }
                    if finalAction == .pr {
                        try await pullRequests.check(
                            repository: repo, forge: baseConfig.git.forge, timeout: baseConfig.limits.timeoutSeconds)
                    }
                }
            }
            baseConfig.git.branch = sharedBranch
            baseConfig.git.base = sharedBase
            try baseConfig.validate(workspace: repo)

            saved.finalAction = finalAction
            saved.status = .running
            saved.detail = nil
            saved.finished = nil
            saved.updated = Date()
            checkpoint = saved
            archivedFiles = saved.archivedFiles
        } else {
            if let flowDelivery = request.flow.delivery, request.configuration == nil {
                baseConfig.workspace.delivery = flowDelivery
            }
            finalAction = request.finalActionOverride ?? request.flow.onComplete
            if finalAction != .none && repo.isGit { baseConfig.workspace.delivery = .git }
            if finalAction != .none && !repo.isGit {
                throw AgentError.message("Flow final action '\(finalAction.rawValue)' requires a Git repository")
            }

            // Resolve shared working branch & base branch up front so all stages commit to one branch.
            sharedBranch = baseConfig.git.branch
            sharedBase = baseConfig.git.base
            if baseConfig.workspace.delivery == .git && repo.isGit {
                if [.squash, .pr].contains(finalAction) {
                    let resolvedBase: String
                    if let configuredBase = sharedBase {
                        resolvedBase = configuredBase
                    } else {
                        resolvedBase = try await repo.currentBranchAsync()
                    }
                    _ = try await repo.gitAsync(["check-ref-format", "--branch", resolvedBase])
                    sharedBase = resolvedBase
                    if sharedBranch == nil {
                        let prefix = (agent.gitBranch ?? agent.executableName).replacingOccurrences(of: "/", with: "-")
                        let safeFlow = AuditArchive.sanitizedBranch(request.flow.name)
                        sharedBranch = "\(prefix)-\(safeFlow)-\(UUID().uuidString.lowercased().prefix(8))"
                    }
                    guard sharedBranch != resolvedBase else {
                        throw AgentError.message(
                            "Flow working branch (\(sharedBranch ?? "")) must differ from base (\(resolvedBase))")
                    }
                    if finalAction == .pr {
                        try await pullRequests.check(
                            repository: repo, forge: baseConfig.git.forge, timeout: baseConfig.limits.timeoutSeconds)
                    }
                } else if sharedBranch == nil {
                    if let branch = agent.gitBranch {
                        sharedBranch = branch
                    } else {
                        sharedBranch = try await repo.currentBranchAsync()
                    }
                }
            }
            baseConfig.git.branch = sharedBranch
            baseConfig.git.base = sharedBase
            try baseConfig.validate(workspace: repo)

            let startStageIndex: Int
            if let stage = request.stage {
                guard let idx = request.flow.stages.firstIndex(where: { $0.name == stage }) else {
                    let available = request.flow.stages.map(\.name).joined(separator: ", ")
                    throw AgentError.message(
                        "Unknown stage '\(stage)' in flow '\(request.flow.name)'. Available stages: \(available)")
                }
                startStageIndex = idx
            } else {
                startStageIndex = 0
            }

            let now = Date()
            let stageCheckpoints = request.flow.stages.enumerated().map { index, stage in
                FlowStageCheckpoint(name: stage.name, status: index < startStageIndex ? .completed : .pending)
            }
            checkpoint = FlowCheckpoint(
                id: UUID().uuidString.lowercased(), flowName: request.flow.name, sourcePath: request.flow.sourcePath,
                delivery: baseConfig.workspace.delivery, finalAction: finalAction, branch: sharedBranch, base: sharedBase,
                status: .running, stages: stageCheckpoints, started: now, updated: now)
        }

        let stop = repo.commonDirectory.appendingPathComponent(agent.executableName + ".stop")
        try? FileManager.default.removeItem(at: stop)
        defer { try? FileManager.default.removeItem(at: stop) }
        try store.saveFlowCheckpoint(checkpoint)

        return try await ExecutionContext.withRuntimeContext(
            stopFile: stop, workspace: baseConfig.workspace, onOutput: onOutput
        ) {
            var stageResults: [FlowStageResult] = []
            var allSucceeded = true
            let totalStages = request.flow.stages.count

            for (index, stage) in request.flow.stages.enumerated() {
                if checkpoint.stages[index].status == .completed {
                    onProgress("Skipping completed stage \(index + 1)/\(totalStages): \(stage.name)")
                    continue
                }
                if ExecutionContext.isCancellationRequested {
                    allSucceeded = false
                    checkpoint.status = .stopped
                    checkpoint.detail = "Cancelled before stage '\(stage.name)'"
                    checkpoint.finished = Date()
                    checkpoint.updated = Date()
                    try? store.saveFlowCheckpoint(checkpoint)
                    break
                }
                if let deadline = request.deadline, Date() >= deadline {
                    allSucceeded = false
                    checkpoint.status = .stopped
                    checkpoint.detail = "Execution window ended before stage '\(stage.name)'"
                    checkpoint.finished = Date()
                    checkpoint.updated = Date()
                    try? store.saveFlowCheckpoint(checkpoint)
                    break
                }

                let stageNow = Date()
                checkpoint.currentStageIndex = index
                checkpoint.currentStageName = stage.name
                checkpoint.stages[index].status = .running
                if checkpoint.stages[index].started == nil { checkpoint.stages[index].started = stageNow }
                checkpoint.stages[index].finished = nil
                checkpoint.updated = stageNow
                try store.saveFlowCheckpoint(checkpoint)

                let effectiveMaxIterations = Flows.effectiveMaxIterations(
                    for: stage, override: baseConfig.limits.maxFlowStageIterations)
                var effectiveStage = stage
                effectiveStage.maxIterations = effectiveMaxIterations
                onStageStart(effectiveStage, index + 1, totalStages)

                var stageConfig = baseConfig
                stageConfig.limits.maxIterations = effectiveMaxIterations
                if baseConfig.workspace.delivery == .git { stageConfig.git.action = .commit }
                if let mode = stage.mode { stageConfig.workspace.mode = mode }
                stageConfig.tasks.enabled = stage.tasks
                if let stageHarness = stage.harness { stageConfig.executor = stageHarness }
                if let stageReviewer = stage.reviewer { stageConfig.reviewer = stageReviewer }
                if let stageInstructions = stage.instructions {
                    if stageConfig.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        stageConfig.instructions = stageInstructions
                    } else {
                        stageConfig.instructions += "\n\n" + stageInstructions
                    }
                }

                let missionOverride: Mission?
                if let inlinePrompt = stage.prompt {
                    stageConfig.mission.name = nil
                    stageConfig.mission.prompt = nil
                    stageConfig.mission.completion = stage.completion
                    missionOverride = Mission(
                        name: "\(request.flow.name):\(stage.name)", summary: stage.name, markdown: inlinePrompt,
                        completion: stage.completion, origin: request.flow.origin, sourcePath: request.flow.sourcePath,
                        mode: stage.mode)
                } else {
                    if let stageMission = stage.mission {
                        stageConfig.mission.name = stageMission
                        stageConfig.mission.prompt = nil
                    }
                    if let criteria = stage.completion { stageConfig.mission.completion = criteria }
                    missionOverride = nil
                }

                let stageRequest = RunRequest(
                    directory: request.directory, configuration: stageConfig, dataDirectory: request.dataDirectory,
                    deadline: request.deadline, force: request.force || index > 0 || request.resume || request.stage != nil,
                    skipChecks: request.skipChecks || (stage.skipChecks ?? false), yolo: request.yolo, verbose: request.verbose)
                let result: RunResult
                do {
                    result = try await executeInternal(
                        stageRequest, harnesses: stage.harness == nil ? harnesses : nil,
                        reviewer: stage.reviewer == nil ? reviewer : nil, missionOverride: missionOverride, acquireLock: false,
                        existingStore: store, existingStopFile: stop, onEvent: onEvent, onProgress: onProgress,
                        onOutput: onOutput, onIteration: onIteration)
                } catch {
                    let failedAt = Date()
                    checkpoint.stages[index].status = .failed
                    checkpoint.stages[index].finished = failedAt
                    checkpoint.status = .stopped
                    checkpoint.detail = String(describing: error)
                    checkpoint.finished = failedAt
                    checkpoint.updated = failedAt
                    try? store.saveFlowCheckpoint(checkpoint)
                    throw error
                }
                for archived in result.archivedFiles where !archivedFiles.contains(archived) { archivedFiles.append(archived) }

                let stageSucceeded: Bool
                switch result.stopReason {
                case .missionCompleted, .queueEmpty: stageSucceeded = true
                case .iterationLimit, .saturationLimit:
                    stageSucceeded = stage.allowIncomplete && (result.records.last?.succeeded ?? true)
                default: stageSucceeded = false
                }
                stageResults.append(FlowStageResult(name: stage.name, result: result, succeeded: stageSucceeded))

                let finishedAt = Date()
                checkpoint.stages[index].iterations += result.records.count
                checkpoint.stages[index].stopReason = result.stopReason
                if let lastID = result.records.last?.id { checkpoint.stages[index].lastRecordID = lastID }
                checkpoint.stages[index].finished = finishedAt
                checkpoint.stages[index].status = stageSucceeded ? .completed : .failed
                checkpoint.archivedFiles = archivedFiles
                checkpoint.updated = finishedAt
                if !stageSucceeded {
                    checkpoint.status = .stopped
                    checkpoint.detail = "Stage '\(stage.name)' stopped (\(result.stopReason.rawValue))"
                    checkpoint.finished = finishedAt
                    try store.saveFlowCheckpoint(checkpoint)
                    allSucceeded = false
                    break
                }
                try store.saveFlowCheckpoint(checkpoint)
            }

            var squashResult: SquashResult?
            var pullRequestURL: String?
            if allSucceeded {
                checkpoint.currentStageIndex = nil
                checkpoint.currentStageName = nil
                if !checkpoint.finalActionCompleted && finalAction != .none {
                    if ExecutionContext.isCancellationRequested {
                        allSucceeded = false
                        let stoppedAt = Date()
                        checkpoint.status = .stopped
                        checkpoint.detail = "Cancelled before final action '\(finalAction.rawValue)'"
                        checkpoint.finished = stoppedAt
                        checkpoint.updated = stoppedAt
                        try store.saveFlowCheckpoint(checkpoint)
                    } else if let deadline = request.deadline, Date() >= deadline {
                        allSucceeded = false
                        let stoppedAt = Date()
                        checkpoint.status = .stopped
                        checkpoint.detail = "Execution window ended before final action '\(finalAction.rawValue)'"
                        checkpoint.finished = stoppedAt
                        checkpoint.updated = stoppedAt
                        try store.saveFlowCheckpoint(checkpoint)
                    } else if baseConfig.workspace.delivery == .git, repo.isGit, let workingBranch = sharedBranch {
                        checkpoint.updated = Date()
                        try store.saveFlowCheckpoint(checkpoint)
                        do {
                            switch finalAction {
                            case .none: break
                            case .squash:
                                if let targetBase = sharedBase,
                                    let sourceSHA = await repo.refAsync("refs/heads/" + workingBranch),
                                    let targetSHA = await repo.refAsync("refs/heads/" + targetBase),
                                    (try? await repo.gitAsync(["rev-parse", sourceSHA + "^{tree}"]))
                                        != (try? await repo.gitAsync(["rev-parse", targetSHA + "^{tree}"]))
                                {
                                    let deleteBranch = request.deleteBranchOnSquash ?? request.flow.deleteBranchOnSquash
                                    var squashHarness = harnesses?.first
                                    if squashHarness == nil {
                                        squashHarness =
                                            (try? await Harnesses.selectAll(
                                                configuration: baseConfig, directory: repo.root, yolo: false))?.first
                                    }
                                    let squashBudget = min(
                                        baseConfig.limits.timeoutSeconds, request.deadline?.timeIntervalSinceNow ?? .infinity)
                                    squashResult = try await squashLocked(
                                        repo: repo, configuration: baseConfig, sourceBranch: workingBranch,
                                        targetBranch: targetBase, harness: squashHarness, useHarness: true,
                                        deleteBranch: deleteBranch, store: store,
                                        deadline: ProcessInfo.processInfo.systemUptime + max(30, squashBudget),
                                        onProgress: onProgress)
                                    if let squashResult {
                                        onProgress(
                                            "Squashed \(workingBranch) into \(targetBase) (\(squashResult.commit.prefix(12)))")
                                        let lastRecord = stageResults.last?.result.records.last
                                        onEvent(
                                            ExecutionEvent(
                                                type: .squashed, sessionID: lastRecord?.sessionID ?? checkpoint.id,
                                                workspace: repo.root.path, record: lastRecord, outcome: "squashed"))
                                    }
                                }
                            case .push, .pr:
                                let targetRef = "refs/heads/" + workingBranch
                                if let commit = await repo.refAsync(targetRef) {
                                    let timeout = min(
                                        baseConfig.limits.timeoutSeconds, request.deadline?.timeIntervalSinceNow ?? .infinity)
                                    let pushed = try await CommandRunner().runAsync(
                                        "/usr/bin/env",
                                        [
                                            "git", "-c", "core.hooksPath=/dev/null", "push", "--", "origin",
                                            targetRef + ":" + targetRef,
                                        ], cwd: repo.root, timeout: max(30, timeout), environment: ["GIT_TERMINAL_PROMPT": "0"])
                                    guard pushed.status == 0 else { throw AgentError.message("Push failed: \(pushed.output)") }
                                    onProgress("Pushed \(workingBranch) (\(commit.prefix(12)))")
                                    if finalAction == .pr, let targetBase = sharedBase {
                                        let body = store.directory.appendingPathComponent(
                                            "flow-pr-\(UUID().uuidString.lowercased()).md")
                                        defer { try? FileManager.default.removeItem(at: body) }
                                        let stageLines = checkpoint.stages.map { "- \($0.name): \($0.iterations) iteration(s)" }
                                            .joined(separator: "\n")
                                        try PrivateFiles.writeFile(
                                            Data(
                                                "Automated flow `\(request.flow.name)` by \(agent.name).\n\nStages:\n\(stageLines)\n"
                                                    .utf8), to: body)
                                        pullRequestURL = try await pullRequests.publish(
                                            repository: repo, branch: workingBranch, base: targetBase,
                                            title: "\(agent.name): \(request.flow.name)", bodyFile: body,
                                            forge: baseConfig.git.forge, timeout: max(30, timeout))
                                        if let pullRequestURL { onProgress("Pull request: \(pullRequestURL)") }
                                    }
                                }
                            }
                        } catch {
                            let failedAt = Date()
                            checkpoint.status = .stopped
                            checkpoint.detail = "Final action '\(finalAction.rawValue)' failed: \(error)"
                            checkpoint.finished = failedAt
                            checkpoint.updated = failedAt
                            try? store.saveFlowCheckpoint(checkpoint)
                            throw error
                        }
                    }
                }
                if allSucceeded {
                    let completedAt = Date()
                    checkpoint.finalActionCompleted = true
                    if let commit = squashResult?.commit { checkpoint.squashCommit = commit }
                    if let pullRequestURL { checkpoint.pullRequest = pullRequestURL }
                    checkpoint.status = .completed
                    checkpoint.detail = nil
                    checkpoint.finished = completedAt
                    checkpoint.updated = completedAt
                    try store.saveFlowCheckpoint(checkpoint)
                }
            }

            return FlowRunResult(
                flowName: request.flow.name, stages: stageResults, squashResult: squashResult, pullRequest: pullRequestURL,
                archivedFiles: archivedFiles, succeeded: allSucceeded, checkpoint: checkpoint)
        }
    }
}
