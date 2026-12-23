import Foundation

/// Settings for a bounded run. A nil configuration loads the product's workspace and user settings.
public struct RunRequest: Sendable {
    public var directory: URL
    public var configuration: Configuration?
    public var dataDirectory: URL?
    public var deadline: Date?
    public var force: Bool
    public var skipChecks: Bool
    public var yolo: Bool
    public var verbose: Bool

    public init(
        directory: URL, configuration: Configuration? = nil, dataDirectory: URL? = nil, deadline: Date? = nil,
        force: Bool = false, skipChecks: Bool = false, yolo: Bool = false, verbose: Bool = false
    ) {
        self.directory = directory
        self.configuration = configuration
        self.dataDirectory = dataDirectory
        self.deadline = deadline
        self.force = force
        self.skipChecks = skipChecks
        self.yolo = yolo
        self.verbose = verbose
    }
}

/// The reason the engine ended its iteration loop, including runs that started no iterations.
public enum RunStopReason: String, Codable, Sendable {
    case iterationLimit, missionCompleted, queueEmpty, deadline, cancelled, timedOut, failureLimit, saturationLimit,
        tokenBudget, terminalFailure
}

public struct RunResult: Sendable {
    public let sessionID: String
    public let records: [Record]
    public let stopReason: RunStopReason
    public let squashCommit: String?
    public let archivedFiles: [String]

    public init(
        sessionID: String, records: [Record], stopReason: RunStopReason, squashCommit: String? = nil,
        archivedFiles: [String] = []
    ) {
        self.sessionID = sessionID
        self.records = records
        self.stopReason = stopReason
        self.squashCommit = squashCommit
        self.archivedFiles = archivedFiles
    }
}

/// Owns one running session. Consume events from one reader and await result for completion.
public struct RunSession: Sendable {
    public let events: AsyncStream<ExecutionEvent>
    public let result: Task<RunResult, Error>
    private let notifier: CancellationNotifier

    init(events: AsyncStream<ExecutionEvent>, result: Task<RunResult, Error>, notifier: CancellationNotifier) {
        self.events = events
        self.result = result
        self.notifier = notifier
    }

    public func cancel() {
        notifier.cancel()
        result.cancel()
    }
}

/// Owns one running multi-stage flow session. Consume events from one reader and await result for completion.
public struct FlowSession: Sendable {
    public let events: AsyncStream<ExecutionEvent>
    public let result: Task<FlowRunResult, Error>
    private let notifier: CancellationNotifier

    init(events: AsyncStream<ExecutionEvent>, result: Task<FlowRunResult, Error>, notifier: CancellationNotifier) {
        self.events = events
        self.result = result
        self.notifier = notifier
    }

    public func cancel() {
        notifier.cancel()
        result.cancel()
    }
}

extension Runner {
    public func start(
        _ request: RunRequest, harnesses: [any HarnessAdapter]? = nil, reviewer: (any HarnessAdapter)? = nil,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) -> RunSession {
        let (events, continuation) = AsyncStream<ExecutionEvent>.makeStream()
        let provider = pullRequestProvider
        let notifier = CancellationNotifier()
        let result = Task<RunResult, Error> { [agent] in
            defer { continuation.finish() }
            return try await ExecutionContext.$cancellationNotifier.withValue(notifier) {
                let runner = Runner(agent: agent)
                runner.pullRequestProvider = provider
                return try await runner.execute(
                    request, harnesses: harnesses, reviewer: reviewer, onEvent: { continuation.yield($0) }, onOutput: onOutput)
            }
        }
        return RunSession(events: events, result: result, notifier: notifier)
    }

    /// Launch a multi-stage `Flow` asynchronously, returning a `FlowSession` for streaming events and cooperative cancellation.
    public func startFlow(
        _ request: FlowRunRequest, harnesses: [any HarnessAdapter]? = nil, reviewer: (any HarnessAdapter)? = nil,
        onStageStart: (@Sendable (FlowStage, Int, Int) -> Void)? = nil, onOutput: (@Sendable (String) -> Void)? = nil
    ) -> FlowSession {
        let (events, continuation) = AsyncStream<ExecutionEvent>.makeStream()
        let provider = pullRequestProvider
        let notifier = CancellationNotifier()
        let result = Task<FlowRunResult, Error> { [agent] in
            defer { continuation.finish() }
            return try await ExecutionContext.$cancellationNotifier.withValue(notifier) {
                let runner = Runner(agent: agent)
                runner.pullRequestProvider = provider
                return try await runner.executeFlow(
                    request, harnesses: harnesses, reviewer: reviewer, onEvent: { continuation.yield($0) },
                    onStageStart: { stage, index, total in onStageStart?(stage, index, total) }, onOutput: onOutput)
            }
        }
        return FlowSession(events: events, result: result, notifier: notifier)
    }

}
