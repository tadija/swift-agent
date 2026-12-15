import Foundation
import ProcessSupport
import Synchronization
#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

public enum AgentError: Error, CustomStringConvertible {
    case message(String)
    case cancelled
    case workspaceBusy
    case timedOut
    public var description: String {
        switch self {
        case .message(let value): return value
        case .cancelled: return "cancelled"
        case .workspaceBusy: return "Another agent run holds this workspace's lock"
        case .timedOut: return "timed_out"
        }
    }
}

/// Thread-safe cooperative cancellation notifier that immediately wakes blocked waits.
final class CancellationNotifier: Sendable {
    private struct State: Sendable {
        var cancelled = false
        var handlers: [UUID: @Sendable () -> Void] = [:]
    }

    private let state = Mutex(State())

    var isCancelled: Bool { state.withLock { $0.cancelled } }

    func cancel() {
        let callbacks: [@Sendable () -> Void] = state.withLock { state in
            guard !state.cancelled else { return [] }
            state.cancelled = true
            let values = Array(state.handlers.values)
            state.handlers.removeAll()
            return values
        }
        for callback in callbacks { callback() }
    }

    @discardableResult func onCancel(_ handler: @escaping @Sendable () -> Void) -> UUID? {
        let id = UUID()
        let alreadyCancelled = state.withLock { state in
            if state.cancelled { return true }
            state.handlers[id] = handler
            return false
        }
        if alreadyCancelled {
            handler()
            return nil
        }
        return id
    }

    func remove(_ id: UUID?) {
        guard let id else { return }
        _ = state.withLock { $0.handlers.removeValue(forKey: id) }
    }
}

public enum ExecutionContext {
    @TaskLocal static var stopFile: URL?
    @TaskLocal static var isRequested: @Sendable () -> Bool = { false }
    @TaskLocal static var cancellationNotifier: CancellationNotifier?
    @TaskLocal static var onOutput: (@Sendable (String) -> Void)?
    @TaskLocal static var sandboxMode: SandboxMode = .off
    @TaskLocal static var sandboxImage: String?
    public static var isCancellationRequested: Bool {
        Task.isCancelled || (cancellationNotifier?.isCancelled == true) || isRequested()
            || stopFile.map { FileManager.default.fileExists(atPath: $0.path) } == true
    }
    static func remaining(until deadline: TimeInterval) throws -> TimeInterval {
        if isCancellationRequested { throw AgentError.cancelled }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { throw AgentError.timedOut }
        return remaining
    }

}

public struct TokenUsage: Codable, Sendable, Equatable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var turns: Int
    public init(inputTokens: Int = 0, outputTokens: Int = 0, turns: Int = 0) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.turns = turns
    }
}

public struct CommandResult: Sendable {
    public let status: Int32
    public let output: String
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool
    public let outputTruncated: Bool
    public let outputIsUTF8: Bool
    public let usage: TokenUsage?
    public init(
        status: Int32, output: String, stdout: String? = nil, stderr: String = "", timedOut: Bool,
        outputTruncated: Bool = false, outputIsUTF8: Bool = true, usage: TokenUsage? = nil
    ) {
        self.status = status
        self.output = output
        self.stdout = stdout ?? output
        self.stderr = stderr
        self.timedOut = timedOut
        self.outputTruncated = outputTruncated
        self.outputIsUTF8 = outputIsUTF8
        self.usage = usage
    }
}

/// Files rather than pipes avoid deadlocks when a child produces large output.
public final class CommandRunner: Sendable {
    public init() {}
    private static let captureLimit = 1_048_576

    private func createOutputFile() throws -> (url: URL, handle: FileHandle) {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw AgentError.message("Cannot create command log") }
        do { return (temporary, try FileHandle(forWritingTo: temporary)) } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private func readTail(of file: URL) throws -> (text: String, truncated: Bool, isUTF8: Bool) {
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        let size = try reader.seekToEnd()
        let limit = UInt64(Self.captureLimit)
        try reader.seek(toOffset: size > limit ? size - limit : 0)
        let data = try reader.read(upToCount: Self.captureLimit) ?? Data()
        return (String(decoding: data, as: UTF8.self), size > limit, String(data: data, encoding: .utf8) != nil)
    }

    public func run(
        _ executable: String, _ arguments: [String], cwd: URL, timeout: TimeInterval = 1800,
        environment: [String: String] = [:], cancellable: Bool = true, streamOutput: Bool = false
    ) throws -> CommandResult {
        let stdoutFile = try createOutputFile()
        defer { try? FileManager.default.removeItem(at: stdoutFile.url) }
        defer { try? stdoutFile.handle.close() }
        let stderrFile = try createOutputFile()
        defer { try? FileManager.default.removeItem(at: stderrFile.url) }
        defer { try? stderrFile.handle.close() }
        let outputCallback = streamOutput ? ExecutionContext.onOutput : nil
        let stdoutReader = outputCallback != nil ? try? FileHandle(forReadingFrom: stdoutFile.url) : nil
        let stderrReader = outputCallback != nil ? try? FileHandle(forReadingFrom: stderrFile.url) : nil
        defer {
            try? stdoutReader?.close()
            try? stderrReader?.close()
        }
        func drainStreams() {
            guard let callback = outputCallback else { return }
            for reader in [stdoutReader, stderrReader].compactMap({ $0 }) {
                while let chunk = try? reader.read(upToCount: 16384), !chunk.isEmpty {
                    callback(String(decoding: chunk, as: UTF8.self))
                }
            }
        }
        let input = open("/dev/null", O_RDONLY | O_CLOEXEC)
        guard input >= 0 else { throw AgentError.message("Cannot open /dev/null") }
        defer { close(input) }
        let inherited = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        let environmentValues = inherited.merging(environment) { _, new in new }.map { "\($0.key)=\($0.value)" }
        let argumentPointers = ([executable] + arguments).map { strdup($0) } + [nil]
        let environmentPointers = environmentValues.map { strdup($0) } + [nil]
        defer {
            argumentPointers.forEach { free($0) }
            environmentPointers.forEach { free($0) }
        }
        var pid: pid_t = 0
        let spawnResult = argumentPointers.withUnsafeBufferPointer { argv in
            environmentPointers.withUnsafeBufferPointer { envp in
                swift_agent_spawn(
                    executable, argv.baseAddress!, envp.baseAddress!, cwd.path, input, stdoutFile.handle.fileDescriptor,
                    stderrFile.handle.fileDescriptor, &pid)
            }
        }
        guard spawnResult == 0 else {
            throw AgentError.message("Cannot launch \(executable): \(String(cString: strerror(spawnResult)))")
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var expired = false
        var status: Int32 = 0
        let wakeup = DispatchSemaphore(value: 0)
        let cancelToken = cancellable ? ExecutionContext.cancellationNotifier?.onCancel { wakeup.signal() } : nil
        defer { ExecutionContext.cancellationNotifier?.remove(cancelToken) }
        #if os(macOS)
            let exitSource = DispatchSource.makeProcessSource(
                identifier: pid, eventMask: .exit, queue: DispatchQueue.global(qos: .userInitiated))
            exitSource.setEventHandler { wakeup.signal() }
            exitSource.resume()
            defer { exitSource.cancel() }
            let baseSlice: TimeInterval = outputCallback != nil ? 0.05 : 0.1
        #else
            var pollInterval: TimeInterval = 0.002
        #endif
        while true {
            drainStreams()
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid { break }
            if waited == -1 {
                if errno == EINTR { continue }
                throw AgentError.message("Cannot wait for child process")
            }
            let now = ProcessInfo.processInfo.systemUptime
            if now >= deadline || (cancellable && ExecutionContext.isCancellationRequested) {
                expired = now >= deadline
                kill(-pid, SIGTERM)
                let grace = ProcessInfo.processInfo.systemUptime + 1
                var reaped = false
                while ProcessInfo.processInfo.systemUptime < grace {
                    if waitpid(pid, &status, WNOHANG) == pid {
                        reaped = true
                        break
                    }
                    let graceRemaining = max(0.001, grace - ProcessInfo.processInfo.systemUptime)
                    _ = wakeup.wait(timeout: .now() + min(0.05, graceRemaining))
                }
                kill(-pid, SIGKILL)
                if !reaped { while waitpid(pid, &status, 0) == -1 && errno == EINTR {} }
                break
            }
            let remaining = max(0.001, deadline - now)
            #if os(macOS)
                _ = wakeup.wait(timeout: .now() + min(baseSlice, remaining))
            #else
                _ = wakeup.wait(timeout: .now() + min(pollInterval, remaining))
                pollInterval = min(pollInterval * 2, outputCallback != nil ? 0.05 : 0.02)
            #endif
        }
        // Clean up ordinary background children even after the main command exited.
        kill(-pid, SIGKILL)
        drainStreams()
        let stdoutStream = try readTail(of: stdoutFile.url)
        let stderrStream = try readTail(of: stderrFile.url)
        let combined: String
        if stderrStream.text.isEmpty {
            combined = stdoutStream.text
        } else if stdoutStream.text.isEmpty {
            combined = stderrStream.text
        } else {
            combined = stdoutStream.text + (stdoutStream.text.hasSuffix("\n") ? "" : "\n") + stderrStream.text
        }
        let exitCode: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        return CommandResult(
            status: exitCode, output: combined, stdout: stdoutStream.text, stderr: stderrStream.text, timedOut: expired,
            outputTruncated: stdoutStream.truncated || stderrStream.truncated,
            outputIsUTF8: stdoutStream.isUTF8 && stderrStream.isUTF8)
    }

    /// Non-blocking Swift Concurrency subprocess execution using event-driven exit/timer sources.
    public func runAsync(
        _ executable: String, _ arguments: [String], cwd: URL, timeout: TimeInterval = 1800,
        environment: [String: String] = [:], cancellable: Bool = true, streamOutput: Bool = false
    ) async throws -> CommandResult {
        let stdoutFile = try createOutputFile()
        let stderrFile = try createOutputFile()
        let input = open("/dev/null", O_RDONLY | O_CLOEXEC)
        guard input >= 0 else {
            try? stdoutFile.handle.close()
            try? stderrFile.handle.close()
            try? FileManager.default.removeItem(at: stdoutFile.url)
            try? FileManager.default.removeItem(at: stderrFile.url)
            throw AgentError.message("Cannot open /dev/null")
        }
        let inherited = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        let environmentValues = inherited.merging(environment) { _, new in new }.map { "\($0.key)=\($0.value)" }
        let argumentPointers = ([executable] + arguments).map { strdup($0) } + [nil]
        let environmentPointers = environmentValues.map { strdup($0) } + [nil]
        var pid: pid_t = 0
        let spawnResult = argumentPointers.withUnsafeBufferPointer { argv in
            environmentPointers.withUnsafeBufferPointer { envp in
                swift_agent_spawn(
                    executable, argv.baseAddress!, envp.baseAddress!, cwd.path, input, stdoutFile.handle.fileDescriptor,
                    stderrFile.handle.fileDescriptor, &pid)
            }
        }
        argumentPointers.forEach { free($0) }
        environmentPointers.forEach { free($0) }
        close(input)
        try? stdoutFile.handle.close()
        try? stderrFile.handle.close()
        guard spawnResult == 0 else {
            try? FileManager.default.removeItem(at: stdoutFile.url)
            try? FileManager.default.removeItem(at: stderrFile.url)
            throw AgentError.message("Cannot launch \(executable): \(String(cString: strerror(spawnResult)))")
        }

        let outputCallback = streamOutput ? ExecutionContext.onOutput : nil
        let stopFile = ExecutionContext.stopFile
        let isRequested = ExecutionContext.isRequested
        let notifier = ExecutionContext.cancellationNotifier
        let queue = DispatchQueue(label: "swag.process.\(pid)", qos: .userInitiated)

        final class ProcessMonitor: @unchecked Sendable {
            let pid: pid_t
            let stdoutURL: URL
            let stderrURL: URL
            let runner: CommandRunner
            let deadline: TimeInterval
            let cancellable: Bool
            let outputCallback: (@Sendable (String) -> Void)?
            let stopFile: URL?
            let isRequested: @Sendable () -> Bool
            let notifier: CancellationNotifier?
            let queue: DispatchQueue

            var started = false
            var pendingCancel = false
            var finished = false
            var terminating = false
            var expired = false
            var graceDeadline: TimeInterval = 0
            var timer: DispatchSourceTimer?
            #if os(macOS)
                var exitSource: DispatchSourceProcess?
            #endif
            var stdoutReader: FileHandle?
            var stderrReader: FileHandle?
            var continuation: CheckedContinuation<CommandResult, Error>?
            var cancelToken: UUID?

            init(
                pid: pid_t, stdoutURL: URL, stderrURL: URL, runner: CommandRunner, deadline: TimeInterval, cancellable: Bool,
                outputCallback: (@Sendable (String) -> Void)?, stopFile: URL?, isRequested: @escaping @Sendable () -> Bool,
                notifier: CancellationNotifier?, queue: DispatchQueue
            ) {
                self.pid = pid
                self.stdoutURL = stdoutURL
                self.stderrURL = stderrURL
                self.runner = runner
                self.deadline = deadline
                self.cancellable = cancellable
                self.outputCallback = outputCallback
                self.stopFile = stopFile
                self.isRequested = isRequested
                self.notifier = notifier
                self.queue = queue
                if outputCallback != nil {
                    self.stdoutReader = try? FileHandle(forReadingFrom: stdoutURL)
                    self.stderrReader = try? FileHandle(forReadingFrom: stderrURL)
                }
            }

            func drainStreams() {
                guard let callback = outputCallback else { return }
                for reader in [stdoutReader, stderrReader].compactMap({ $0 }) {
                    while let chunk = try? reader.read(upToCount: 16384), !chunk.isEmpty {
                        callback(String(decoding: chunk, as: UTF8.self))
                    }
                }
            }

            func finish(status: Int32?, error: Error?) {
                guard !finished else { return }
                finished = true
                timer?.cancel()
                timer = nil
                #if os(macOS)
                    exitSource?.cancel()
                    exitSource = nil
                #endif
                notifier?.remove(cancelToken)
                cancelToken = nil
                kill(-pid, SIGKILL)
                drainStreams()
                try? stdoutReader?.close()
                try? stderrReader?.close()
                stdoutReader = nil
                stderrReader = nil
                let continuation = self.continuation
                self.continuation = nil
                defer {
                    try? FileManager.default.removeItem(at: stdoutURL)
                    try? FileManager.default.removeItem(at: stderrURL)
                }
                if let error {
                    continuation?.resume(throwing: error)
                    return
                }
                do {
                    let stdoutStream = try runner.readTail(of: stdoutURL)
                    let stderrStream = try runner.readTail(of: stderrURL)
                    let combined: String
                    if stderrStream.text.isEmpty {
                        combined = stdoutStream.text
                    } else if stdoutStream.text.isEmpty {
                        combined = stderrStream.text
                    } else {
                        combined = stdoutStream.text + (stdoutStream.text.hasSuffix("\n") ? "" : "\n") + stderrStream.text
                    }
                    let rawStatus = status ?? 0
                    let exitCode: Int32 = (rawStatus & 0x7f) == 0 ? (rawStatus >> 8) & 0xff : 128 + (rawStatus & 0x7f)
                    continuation?.resume(
                        returning: CommandResult(
                            status: exitCode, output: combined, stdout: stdoutStream.text, stderr: stderrStream.text,
                            timedOut: expired, outputTruncated: stdoutStream.truncated || stderrStream.truncated,
                            outputIsUTF8: stdoutStream.isUTF8 && stderrStream.isUTF8))
                } catch { continuation?.resume(throwing: error) }
            }

            func beginTermination(timedOut: Bool) {
                guard !finished else { return }
                if !terminating {
                    terminating = true
                    if timedOut { expired = true }
                    graceDeadline = ProcessInfo.processInfo.systemUptime + 1.0
                    kill(-pid, SIGTERM)
                }
            }

            func requestCancel() {
                guard cancellable, !finished else { return }
                if started {
                    beginTermination(timedOut: false)
                    checkProcess()
                } else {
                    pendingCancel = true
                }
            }

            func start(continuation: CheckedContinuation<CommandResult, Error>, taskCancelled: Bool) {
                self.continuation = continuation
                started = true
                if cancellable { cancelToken = notifier?.onCancel { self.queue.async { self.requestCancel() } } }
                #if os(macOS)
                    let exitSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
                    exitSource.setEventHandler { self.checkProcess() }
                    self.exitSource = exitSource
                    exitSource.resume()
                #endif
                let timer = DispatchSource.makeTimerSource(queue: queue)
                let intervalMs = outputCallback != nil ? 25 : 50
                timer.schedule(deadline: .now(), repeating: .milliseconds(intervalMs))
                timer.setEventHandler { self.checkProcess() }
                self.timer = timer
                timer.resume()
                if cancellable && (taskCancelled || pendingCancel) { beginTermination(timedOut: false) }
                checkProcess()
            }

            func checkProcess() {
                guard !finished else { return }
                drainStreams()
                var status: Int32 = 0
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid {
                    finish(status: status, error: nil)
                    return
                }
                if waited == -1 && errno != EINTR {
                    finish(status: nil, error: AgentError.message("Cannot wait for child process"))
                    return
                }
                let now = ProcessInfo.processInfo.systemUptime
                let stopRequested =
                    cancellable
                    && (isRequested() || (notifier?.isCancelled == true)
                        || stopFile.map { FileManager.default.fileExists(atPath: $0.path) } == true)
                if now >= deadline || stopRequested { beginTermination(timedOut: now >= deadline) }
                if terminating && now >= graceDeadline {
                    kill(-pid, SIGKILL)
                    while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
                    finish(status: status, error: nil)
                }
            }
        }

        let monitor = ProcessMonitor(
            pid: pid, stdoutURL: stdoutFile.url, stderrURL: stderrFile.url, runner: self,
            deadline: ProcessInfo.processInfo.systemUptime + timeout, cancellable: cancellable, outputCallback: outputCallback,
            stopFile: stopFile, isRequested: isRequested, notifier: notifier, queue: queue)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let taskCancelled = Task.isCancelled
                queue.async { monitor.start(continuation: continuation, taskCancelled: taskCancelled) }
            }
        } onCancel: {
            if cancellable { queue.async { monitor.requestCancel() } }
        }
    }
}
