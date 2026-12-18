import Foundation

/// Versioned lifecycle envelope. Deliberately excludes prompts, commands, logs, and configuration secrets.
public struct ExecutionEvent: Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case baselineCheckFinished = "baseline_check_finished"
        case verificationCheckFinished = "verification_check_finished"
        case runStarted = "run_started"
        case runFinished = "run_finished"
        case iterationStarted = "iteration_started"
        case iterationFinished = "iteration_finished"
        case phaseStarted = "phase_started"
        case harnessStarted = "harness_started"
        case harnessFinished = "harness_finished"
        case verificationStarted = "verification_started"
        case verificationFinished = "verification_finished"
        case reviewStarted = "review_started"
        case reviewFinished = "review_finished"
        case deliveryFinished = "delivery_finished"
        case squashed = "squashed"
        case missionCompleted = "mission_completed"
        case failure = "failure"
        case taskClaimed = "task_claimed"
        case taskResumed = "task_resumed"
        case taskCompleted = "task_completed"
    }

    public let schemaVersion: Int
    public let type: Kind
    public let timestamp: Date
    public let sessionID: String
    public let iterationID: String?
    public let workspace: String
    public let delivery: Delivery?
    public let mode: ExecutionMode?
    public let gitAction: GitAction?
    public let branch: String?
    public let harness: String?
    public let phase: String?
    public let terminal: Bool?
    public let outcome: String?
    public let taskPath: String?
    public let baselineCheckCount: Int?
    public let failedBaselineCheckCount: Int?
    public let checkCount: Int?
    public let failedCheckCount: Int?
    public let usage: TokenUsage?

    public init(
        type: Kind, sessionID: String, workspace: String, record: Record? = nil, outcome: String? = nil, taskPath: String? = nil
    ) {
        schemaVersion = 2
        self.type = type
        timestamp = Date()
        self.sessionID = sessionID
        self.workspace = workspace
        iterationID = record?.id
        delivery = record?.delivery
        mode = record?.mode
        gitAction = record?.gitAction
        branch = record?.branch
        harness = record?.harness
        phase = record?.phase
        terminal = record?.terminal
        self.outcome = outcome ?? record?.outcome.rawValue
        self.taskPath = taskPath ?? record?.taskPath
        baselineCheckCount = record.map { $0.baselineChecks.count }
        failedBaselineCheckCount = record.map { $0.baselineChecks.filter { $0.status != 0 }.count }
        checkCount = record.map { $0.checks.count }
        failedCheckCount = record.map { $0.checks.filter { $0.status != 0 }.count }
        usage = record?.usage
    }
}
