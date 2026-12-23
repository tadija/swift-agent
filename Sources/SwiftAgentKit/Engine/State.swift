import Foundation
#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

struct RepositoryLock {
    let descriptor: Int32
    init(at url: URL) throws {
        descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw AgentError.message("Cannot open workspace lock at \(url.path): \(String(cString: strerror(errno)))")
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw AgentError.workspaceBusy
        }
    }
    func release() {
        flock(descriptor, LOCK_UN);
        close(descriptor)
    }
}

public struct Check: Codable, Sendable {
    public let command: String
    public let status: Int32
    public let output: String
}

public struct Record: Codable, Sendable {
    public enum Outcome: String, Codable, Sendable, Equatable, CaseIterable, CustomStringConvertible {
        case running
        case changed
        case committed
        case pushed
        case prOpened = "pr_opened"
        case noCandidate = "no_candidate"
        case completed
        case rejected
        case verificationFailed = "verification_failed"
        case harnessFailed = "harness_failed"
        case reviewRejected = "review_rejected"
        case reviewFailed = "review_failed"
        case taskTransitionFailed = "task_transition_failed"
        case timedOut = "timed_out"
        case cancelled
        case interrupted

        public var description: String { rawValue }

        public var isSuccess: Bool {
            switch self {
            case .completed, .changed, .committed, .pushed, .prOpened, .noCandidate: true
            default: false
            }
        }
    }

    public let id: String
    public var delivery: Delivery = .git
    public var gitAction: GitAction?
    public var mode: ExecutionMode = .standard
    public var checkout: String?
    public var pullRequest: String?
    public let sessionID: String
    public let harness: String
    public internal(set) var terminal: Bool = false
    public let repository: String
    public let branch: String
    public let started: Date
    public var finished: Date?
    public var phase: String?
    public var phaseSeconds: [String: Double] = [:]
    public var outcome: Outcome
    public var baseline: String?
    public var commit: String?
    public var task: String?
    public var paths: [String] = []
    public var baselineChecks: [Check] = []
    public var checks: [Check] = []
    public var detail: String?
    public var review: ReviewResult?
    public var taskPath: String?
    public var usage: TokenUsage?
    public var logPath: String?
    public var archivedFiles: [String] = []

    public init(
        id: String, delivery: Delivery = .git, gitAction: GitAction? = nil, mode: ExecutionMode = .standard,
        checkout: String? = nil, pullRequest: String? = nil, sessionID: String, harness: String, terminal: Bool = false,
        repository: String, branch: String, started: Date, finished: Date? = nil, phase: String? = nil,
        phaseSeconds: [String: Double] = [:], outcome: Outcome, baseline: String? = nil, commit: String? = nil,
        task: String? = nil, paths: [String] = [], baselineChecks: [Check] = [], checks: [Check] = [], detail: String? = nil,
        review: ReviewResult? = nil, taskPath: String? = nil, usage: TokenUsage? = nil, logPath: String? = nil,
        archivedFiles: [String] = []
    ) {
        self.id = id
        self.delivery = delivery
        self.gitAction = gitAction
        self.mode = mode
        self.checkout = checkout
        self.pullRequest = pullRequest
        self.sessionID = sessionID
        self.harness = harness
        self.terminal = terminal
        self.repository = repository
        self.branch = branch
        self.started = started
        self.finished = finished
        self.phase = phase
        self.phaseSeconds = phaseSeconds
        self.outcome = outcome
        self.baseline = baseline
        self.commit = commit
        self.task = task
        self.paths = paths
        self.baselineChecks = baselineChecks
        self.checks = checks
        self.detail = detail
        self.review = review
        self.taskPath = taskPath
        self.usage = usage
        self.logPath = logPath
        self.archivedFiles = archivedFiles
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        delivery = try container.decodeIfPresent(Delivery.self, forKey: .delivery) ?? .git
        gitAction = try container.decodeIfPresent(GitAction.self, forKey: .gitAction)
        mode = try container.decodeIfPresent(ExecutionMode.self, forKey: .mode) ?? .standard
        checkout = try container.decodeIfPresent(String.self, forKey: .checkout)
        pullRequest = try container.decodeIfPresent(String.self, forKey: .pullRequest)
        sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID) ?? id
        harness = try container.decodeIfPresent(String.self, forKey: .harness) ?? "unknown"
        terminal = try container.decodeIfPresent(Bool.self, forKey: .terminal) ?? false
        repository = try container.decode(String.self, forKey: .repository)
        branch = try container.decode(String.self, forKey: .branch)
        started = try Self.decodeDate(from: container, forKey: .started)
        finished = try Self.decodeDateIfPresent(from: container, forKey: .finished)
        phase = try container.decodeIfPresent(String.self, forKey: .phase)
        phaseSeconds = try container.decodeIfPresent([String: Double].self, forKey: .phaseSeconds) ?? [:]
        outcome = try container.decode(Outcome.self, forKey: .outcome)
        baseline = try container.decodeIfPresent(String.self, forKey: .baseline)
        commit = try container.decodeIfPresent(String.self, forKey: .commit)
        task = try container.decodeIfPresent(String.self, forKey: .task)
        paths = try container.decodeIfPresent([String].self, forKey: .paths) ?? []
        baselineChecks = try container.decodeIfPresent([Check].self, forKey: .baselineChecks) ?? []
        checks = try container.decodeIfPresent([Check].self, forKey: .checks) ?? []
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
        review = try container.decodeIfPresent(ReviewResult.self, forKey: .review)
        taskPath = try container.decodeIfPresent(String.self, forKey: .taskPath)
        usage = try container.decodeIfPresent(TokenUsage.self, forKey: .usage)
        logPath = try container.decodeIfPresent(String.self, forKey: .logPath)
        archivedFiles = try container.decodeIfPresent([String].self, forKey: .archivedFiles) ?? []
    }

    private static func decodeDate<K: CodingKey>(from container: KeyedDecodingContainer<K>, forKey key: K) throws -> Date {
        do { return try container.decode(Date.self, forKey: key) } catch {
            if let string = try? container.decode(String.self, forKey: key), let parsed = StateStore.parseISO8601Date(string) {
                return parsed
            }
            if let interval = try? container.decode(Double.self, forKey: key) {
                return Date(timeIntervalSinceReferenceDate: interval)
            }
            throw error
        }
    }

    private static func decodeDateIfPresent<K: CodingKey>(
        from container: KeyedDecodingContainer<K>, forKey key: K
    ) throws -> Date? {
        guard container.contains(key), !(try container.decodeNil(forKey: key)) else { return nil }
        return try decodeDate(from: container, forKey: key)
    }
}

extension Record {
    mutating func finishPhase(started: TimeInterval) {
        if let phase { phaseSeconds[phase] = ProcessInfo.processInfo.systemUptime - started }
    }

    public var succeeded: Bool { outcome.isSuccess }

}

struct StateStore {
    let directory: URL
    init(repository: Workspace, dataDirectory: URL?, agent: AgentDefinition = .generic) throws {
        let dir = Self.stateDirectory(for: repository, dataDirectory: dataDirectory, agent: agent)
        try Self.validateAndCreate(directory: dir, worktreeFields: try repository.worktreeFields())
        directory = dir
    }
    private init(validatedDirectory: URL) { directory = validatedDirectory }
    static func openAsync(
        repository: Workspace, dataDirectory: URL?, agent: AgentDefinition = .generic
    ) async throws -> StateStore {
        let dir = stateDirectory(for: repository, dataDirectory: dataDirectory, agent: agent)
        try validateAndCreate(directory: dir, worktreeFields: try await repository.worktreeFieldsAsync())
        return StateStore(validatedDirectory: dir)
    }
    private static func stateDirectory(for repository: Workspace, dataDirectory: URL?, agent: AgentDefinition) -> URL {
        // Hex encoding is stable and collision-free, unlike Swift's randomized Hasher.
        let identity = repository.commonDirectory.path.utf8.map { String(format: "%02x", $0) }.joined()
        // Split long identities into path components to respect filesystem component limits.
        let components = stride(from: 0, to: identity.count, by: 100).map { offset in
            String(identity.dropFirst(offset).prefix(100))
        }
        let base = dataDirectory ?? baseDirectory(agent: agent)
        return components.reduce(base.appendingPathComponent("repositories")) { $0.appendingPathComponent($1) }
    }
    private static func validateAndCreate(directory: URL, worktreeFields: [Substring]) throws {
        let statePath = canonicalPath(for: directory)
        for field in worktreeFields where field.hasPrefix("worktree ") {
            let checkout = URL(fileURLWithPath: String(field.dropFirst("worktree ".count))).standardizedFileURL
                .resolvingSymlinksInPath().path
            guard statePath != checkout, !statePath.hasPrefix(checkout == "/" ? "/" : checkout + "/") else {
                throw AgentError.message("Agent data directory must be outside the workspace and all Git worktrees")
            }
        }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    static func baseDirectory(agent: AgentDefinition) -> URL {
        let base =
            ProcessInfo.processInfo.environment["XDG_DATA_HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share")
        return base.appendingPathComponent(agent.executableName)
    }

    private static func canonicalPath(for directory: URL) -> String {
        // Foundation can only resolve symlinks reliably on the existing prefix.
        let url = directory.standardizedFileURL
        var ancestor = url
        var suffix: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" {
            suffix.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        return suffix.reversed().reduce(ancestor.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }.path
    }

    private static let iso8601FractionalStyle = Date.ISO8601FormatStyle(
        includingFractionalSeconds: true, timeZone: TimeZone(secondsFromGMT: 0)!)

    static func makeEncoder(prettyPrinted: Bool) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom(Self.encodeDate(_:to:))
        if prettyPrinted { encoder.outputFormatting = [.prettyPrinted, .sortedKeys] }
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom(Self.decodeDate(from:))
        return decoder
    }

    static func encodeDate(_ date: Date, to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(date.formatted(iso8601FractionalStyle))
    }

    static func parseISO8601Date(_ string: String) -> Date? {
        if let date = try? Date(string, strategy: iso8601FractionalStyle) { return date }
        return try? Date(string, strategy: .iso8601)
    }

    static func decodeDate(from decoder: Decoder) throws -> Date {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self) {
            if let parsed = parseISO8601Date(string) { return parsed }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date string: \(string)")
        }
        if let interval = try? container.decode(Double.self) { return Date(timeIntervalSinceReferenceDate: interval) }
        throw DecodingError.dataCorruptedError(
            in: container, debugDescription: "Expected ISO-8601 date string or numeric Foundation timestamp")
    }

    var latest: Record? {
        get throws {
            let url = directory.appendingPathComponent("latest.json")
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return try Self.makeDecoder().decode(Record.self, from: Data(contentsOf: url))
        }
    }
    private struct HistoryIndexEntry: Codable {
        let id: String
        let branch: String
        let started: Date
        let filename: String
    }

    private static let metadataFilenames: Set<String> = ["latest.json", "branches.json", "index.json", "flow.json"]

    private var indexURL: URL { directory.appendingPathComponent("index.json") }
    private var flowCheckpointURL: URL { directory.appendingPathComponent("flow.json") }

    var flowCheckpoint: FlowCheckpoint? {
        get throws {
            guard FileManager.default.fileExists(atPath: flowCheckpointURL.path) else { return nil }
            return try Self.makeDecoder().decode(FlowCheckpoint.self, from: Data(contentsOf: flowCheckpointURL))
        }
    }

    func saveFlowCheckpoint(_ checkpoint: FlowCheckpoint) throws {
        let data = try Self.makeEncoder(prettyPrinted: true).encode(checkpoint)
        try PrivateFiles.replaceFile(data, at: flowCheckpointURL)
    }

    private func loadAndReconcileIndex(persist: Bool = false) throws -> [String: HistoryIndexEntry] {
        let decoder = Self.makeDecoder()
        var index: [String: HistoryIndexEntry] =
            (try? Data(contentsOf: indexURL)).flatMap { try? decoder.decode([String: HistoryIndexEntry].self, from: $0) } ?? [:]
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter {
            $0.pathExtension == "json" && !Self.metadataFilenames.contains($0.lastPathComponent)
        }
        let present = Set(files.map(\.lastPathComponent))
        var dirty = false
        for key in Array(index.keys) where !present.contains(key) {
            index.removeValue(forKey: key)
            dirty = true
        }
        for url in files {
            let name = url.lastPathComponent
            guard index[name] == nil else { continue }
            guard let data = try? Data(contentsOf: url), let record = try? decoder.decode(Record.self, from: data) else {
                continue
            }
            index[name] = HistoryIndexEntry(id: record.id, branch: record.branch, started: record.started, filename: name)
            dirty = true
        }
        if persist, dirty, let data = try? Self.makeEncoder(prettyPrinted: false).encode(index) {
            try? PrivateFiles.replaceFile(data, at: indexURL)
        }
        return index
    }

    func history(limit: Int? = nil) throws -> [Record] {
        let decoder = Self.makeDecoder()
        let entries = try loadAndReconcileIndex(persist: false).values.sorted {
            $0.started != $1.started ? $0.started > $1.started : $0.id > $1.id
        }
        let selected = limit.map { Array(entries.prefix(max(0, $0))) } ?? entries
        return selected.compactMap { entry in
            let url = directory.appendingPathComponent(entry.filename)
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? decoder.decode(Record.self, from: data)
        }.sorted { $0.started != $1.started ? $0.started > $1.started : $0.id > $1.id }
    }

    func recent(branch: String) throws -> [Record] {
        let decoder = Self.makeDecoder()
        let entries = try loadAndReconcileIndex(persist: false).values.filter { $0.branch == branch }.sorted {
            $0.started != $1.started ? $0.started > $1.started : $0.id > $1.id
        }.prefix(10)
        return entries.compactMap { entry in
            let url = directory.appendingPathComponent(entry.filename)
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? decoder.decode(Record.self, from: data)
        }.sorted { $0.started != $1.started ? $0.started > $1.started : $0.id > $1.id }
    }

    @discardableResult func prune(keeping count: Int) throws -> Int {
        guard count >= 0 else { throw AgentError.message("Retention count must be zero or greater") }
        let latestID = try? latest?.id
        let records = try history()
        guard records.count > count else { return 0 }
        let protectedIDs = Set(records.filter { $0.id == latestID || $0.outcome == .running }.map(\.id))
        var remainingBudget = max(0, count - protectedIDs.count)
        var removed = 0
        var index = try loadAndReconcileIndex(persist: true)
        for record in records {
            if protectedIDs.contains(record.id) { continue }
            if remainingBudget > 0 {
                remainingBudget -= 1
                continue
            }
            let filename = record.id + ".json"
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(filename))
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(record.id + ".log"))
            index.removeValue(forKey: filename)
            removed += 1
        }
        if removed > 0, let data = try? Self.makeEncoder(prettyPrinted: false).encode(index) {
            try? PrivateFiles.replaceFile(data, at: indexURL)
        }
        return removed
    }

    func ownedBranches() throws -> [String: String] {
        let url = directory.appendingPathComponent("branches.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
    }
    func own(branch: String, commit: String) throws {
        var branches = try ownedBranches()
        branches[branch] = commit
        try PrivateFiles.replaceFile(try JSONEncoder().encode(branches), at: directory.appendingPathComponent("branches.json"))
    }
    func saveLog(_ text: String, for recordID: String) -> URL? {
        guard !text.isEmpty, Self.isSafeRecordID(recordID) else { return nil }
        let url = directory.appendingPathComponent(recordID + ".log")
        do {
            try PrivateFiles.replaceFile(Data(text.utf8), at: url)
            return url
        } catch { return nil }
    }

    private static func isSafeRecordID(_ id: String) -> Bool {
        !id.isEmpty && !id.contains("/") && !id.contains("..") && id != "."
    }

    func record(matchingID prefix: String) throws -> Record {
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isSafeRecordID(trimmed) else { throw AgentError.message("Invalid iteration ID: \(prefix)") }
        let entries = try loadAndReconcileIndex(persist: false).values
        let exact = entries.filter { $0.id == trimmed }
        let matched = exact.isEmpty ? entries.filter { $0.id.hasPrefix(trimmed) } : exact
        guard !matched.isEmpty else { throw AgentError.message("No iteration matching ID '\(trimmed)'") }
        guard matched.count == 1 else {
            let ids = matched.map(\.id).sorted().prefix(5).joined(separator: ", ")
            throw AgentError.message("Ambiguous iteration ID '\(trimmed)'; matches: \(ids)")
        }
        let url = directory.appendingPathComponent(matched[0].filename)
        return try Self.makeDecoder().decode(Record.self, from: Data(contentsOf: url))
    }

    func loadLog(for record: Record) throws -> String? {
        let candidate: URL
        if let logPath = record.logPath {
            guard logPath.hasPrefix("/") else {
                throw AgentError.message("Iteration log path must stay within state directory: \(logPath)")
            }
            candidate = URL(fileURLWithPath: logPath)
        } else {
            guard Self.isSafeRecordID(record.id) else { throw AgentError.message("Invalid iteration ID: \(record.id)") }
            candidate = directory.appendingPathComponent(record.id + ".log")
        }
        let resolvedDirectory = Self.canonicalPath(for: directory)
        let resolvedCandidate = Self.canonicalPath(for: candidate)
        let prefix = resolvedDirectory == "/" ? "/" : resolvedDirectory + "/"
        guard resolvedCandidate != resolvedDirectory, resolvedCandidate.hasPrefix(prefix) else {
            throw AgentError.message("Iteration log path must stay within state directory: \(candidate.path)")
        }
        let targetPath = candidate.standardizedFileURL.path
        let fd = open(targetPath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            let err = errno
            if err == ENOENT { return nil }
            if err == ELOOP { throw AgentError.message("Iteration log path must not be a symbolic link: \(candidate.path)") }
            throw AgentError.message("Cannot read iteration log at \(candidate.path): \(String(cString: strerror(err)))")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var statInfo = stat()
        guard fstat(fd, &statInfo) == 0 else {
            throw AgentError.message("Cannot inspect iteration log at \(candidate.path): \(String(cString: strerror(errno)))")
        }
        guard (statInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw AgentError.message("Iteration log path must be a regular file: \(candidate.path)")
        }
        let data = try handle.readToEnd() ?? Data()
        guard let text = String(data: data, encoding: .utf8) else {
            throw AgentError.message("Iteration log at \(candidate.path) is not valid UTF-8")
        }
        return text
    }

    func save(_ record: Record, updateIndex: Bool = false) throws {
        guard Self.isSafeRecordID(record.id) else { throw AgentError.message("Invalid iteration ID: \(record.id)") }
        let data = try Self.makeEncoder(prettyPrinted: true).encode(record)
        let filename = record.id + ".json"
        let recordURL = directory.appendingPathComponent(filename)
        let isNew = !FileManager.default.fileExists(atPath: recordURL.path)
        try PrivateFiles.replaceFile(data, at: recordURL)
        try PrivateFiles.replaceFile(data, at: directory.appendingPathComponent("latest.json"))
        guard isNew || updateIndex || record.finished != nil else { return }
        let decoder = Self.makeDecoder()
        var index =
            (try? Data(contentsOf: indexURL)).flatMap { try? decoder.decode([String: HistoryIndexEntry].self, from: $0) } ?? [:]
        if isNew || updateIndex || index[filename] == nil {
            index[filename] = HistoryIndexEntry(
                id: record.id, branch: record.branch, started: record.started, filename: filename)
            if let indexData = try? Self.makeEncoder(prettyPrinted: false).encode(index) {
                try? PrivateFiles.replaceFile(indexData, at: indexURL)
            }
        }
    }
}
