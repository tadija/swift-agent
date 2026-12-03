import Foundation

/// Versioned lifecycle envelope. Deliberately excludes prompts, commands, logs, and configuration secrets.
public struct ExecutionEvent: Codable, Sendable {
    public let schemaVersion: Int
    public let type: String
    public let timestamp: Date
    public let sessionID: String
    public let iterationID: String?
    public let workspace: String
    public let mode: DeliveryMode?
    public let layout: WorkspaceLayout?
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

    public init(
        type: String, sessionID: String, workspace: String, record: Record? = nil, outcome: String? = nil,
        taskPath: String? = nil
    ) {
        schemaVersion = 1
        self.type = type
        timestamp = Date()
        self.sessionID = sessionID
        self.workspace = workspace
        iterationID = record?.id
        mode = record?.mode
        layout = record?.layout
        branch = record?.branch
        harness = record?.harness
        phase = record?.phase
        terminal = record?.terminal
        self.outcome = outcome ?? record?.outcome
        self.taskPath = taskPath ?? record?.taskPath
        baselineCheckCount = record.map { $0.baselineChecks.count }
        failedBaselineCheckCount = record.map { $0.baselineChecks.filter { $0.status != 0 }.count }
        checkCount = record.map { $0.checks.count }
        failedCheckCount = record.map { $0.checks.filter { $0.status != 0 }.count }
    }
}
