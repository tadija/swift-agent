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

    public init(
        directory: URL, configuration: Configuration? = nil, dataDirectory: URL? = nil, deadline: Date? = nil,
        force: Bool = false, skipChecks: Bool = false, yolo: Bool = false
    ) {
        self.directory = directory
        self.configuration = configuration
        self.dataDirectory = dataDirectory
        self.deadline = deadline
        self.force = force
        self.skipChecks = skipChecks
        self.yolo = yolo
    }
}

/// The reason the engine ended its iteration loop, including runs that started no iterations.
public enum RunStopReason: String, Codable, Sendable {
    case iterationLimit, missionCompleted, queueEmpty, deadline, cancelled, timedOut, failureLimit, saturationLimit,
        terminalFailure
}

public struct RunResult: Sendable {
    public let sessionID: String
    public let records: [Record]
    public let stopReason: RunStopReason
}

/// Owns one running session. Consume events from one reader and await result for completion.
public struct RunSession: Sendable {
    public let events: AsyncStream<ExecutionEvent>
    public let result: Task<RunResult, Error>
    public func cancel() { result.cancel() }
}

private final class RunCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    var requested: Bool { lock.withLock { cancelled } }
}

extension Runner {
    public func start(
        _ request: RunRequest, harnesses: [any HarnessAdapter & Sendable]? = nil,
        reviewer: (any HarnessAdapter & Sendable)? = nil
    ) -> RunSession {
        let (events, continuation) = AsyncStream<ExecutionEvent>.makeStream()
        let cancellation = RunCancellation()
        let result = Task<RunResult, Error> { [agent] in
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { completion in
                    DispatchQueue.global(qos: .utility).async {
                        defer { continuation.finish() }
                        completion.resume(
                            with: Result {
                                try ExecutionContext.$isRequested.withValue({ cancellation.requested }) {
                                    try Runner(agent: agent).execute(
                                        request, harnesses: harnesses, reviewer: reviewer, onEvent: { continuation.yield($0) })
                                }
                            })
                    }
                }
            } onCancel: {
                cancellation.cancel()
            }
        }
        return RunSession(events: events, result: result)
    }

}
