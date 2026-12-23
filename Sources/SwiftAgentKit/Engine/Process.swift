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
    @TaskLocal static var sandboxEnv: [String] = []
    @TaskLocal static var sandboxWritablePaths: [String] = []
    @TaskLocal static var sandboxMemory: String?
    @TaskLocal static var sandboxCPUs: String?
    @TaskLocal static var sandboxAllowHostTempDirectory: Bool = true
    @TaskLocal static var localSandboxAvailabilityOverride: Bool?
    @TaskLocal static var allowNativeTools: Bool = true

    static func withRuntimeContext<T>(
        stopFile: URL?, workspace: WorkspaceConfiguration, onOutput: (@Sendable (String) -> Void)?,
        operation: () async throws -> T
    ) async throws -> T {
        try await $stopFile.withValue(stopFile) {
            try await $sandboxMode.withValue(workspace.sandbox) {
                try await $sandboxImage.withValue(workspace.sandboxImage) {
                    try await $sandboxEnv.withValue(workspace.sandboxEnv) {
                        try await $sandboxWritablePaths.withValue(workspace.sandboxWritablePaths) {
                            try await $sandboxMemory.withValue(workspace.sandboxMemory) {
                                try await $sandboxCPUs.withValue(workspace.sandboxCPUs) {
                                    try await $onOutput.withValue(onOutput) { try await operation() }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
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
    public var cachedInputTokens: Int?
    public init(inputTokens: Int = 0, outputTokens: Int = 0, turns: Int = 0, cachedInputTokens: Int? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.turns = turns
        self.cachedInputTokens = cachedInputTokens
    }

    public var formattedSummary: String {
        let cached = cachedInputTokens.flatMap { $0 > 0 ? " (\($0) cached)" : nil } ?? ""
        return "\(turns) turn(s), \(inputTokens) input\(cached) / \(outputTokens) output tokens"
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
    public let transcript: String?
    public init(
        status: Int32, output: String, stdout: String? = nil, stderr: String = "", timedOut: Bool,
        outputTruncated: Bool = false, outputIsUTF8: Bool = true, usage: TokenUsage? = nil, transcript: String? = nil
    ) {
        self.status = status
        self.output = output
        self.stdout = stdout ?? output
        self.stderr = stderr
        self.timedOut = timedOut
        self.outputTruncated = outputTruncated
        self.outputIsUTF8 = outputIsUTF8
        self.usage = usage
        self.transcript = transcript
    }
}

/// Incrementally decodes UTF-8 byte chunks without corrupting multi-byte scalars split across reads.
struct UTF8ChunkDecoder: Sendable {
    private var pending = Data()

    mutating func decode(_ chunk: Data) -> String {
        guard !chunk.isEmpty else { return "" }
        pending.append(chunk)
        let trailing = Self.incompleteTrailingByteCount(in: pending)
        let completeCount = pending.count - trailing
        guard completeCount > 0 else { return "" }
        let complete = pending.prefix(completeCount)
        pending.removeFirst(completeCount)
        return String(decoding: complete, as: UTF8.self)
    }

    mutating func finish() -> String {
        guard !pending.isEmpty else { return "" }
        let remainder = pending
        pending.removeAll(keepingCapacity: false)
        return String(decoding: remainder, as: UTF8.self)
    }

    private static func incompleteTrailingByteCount(in data: Data) -> Int {
        guard !data.isEmpty else { return 0 }
        let inspectCount = min(3, data.count)
        let tail = Array(data.suffix(inspectCount))
        for offset in 1...inspectCount {
            let byte = tail[tail.count - offset]
            if byte & 0x80 == 0 { return 0 }  // ASCII ends cleanly
            if byte & 0xC0 == 0x80 { continue }  // Continuation byte; keep scanning back for lead byte
            let expectedLength: Int
            if byte & 0xE0 == 0xC0 {
                expectedLength = 2
            } else if byte & 0xF0 == 0xE0 {
                expectedLength = 3
            } else if byte & 0xF8 == 0xF0 {
                expectedLength = 4
            } else {
                return 0  // Invalid lead byte; let UTF-8 decoder emit replacement
            }
            return offset < expectedLength ? offset : 0
        }
        return 0
    }
}

/// Helpers for creating per-invocation private directories and files without permission TOCTOU windows.
extension FileManager {
    /// Best-effort removal for stop-file cleanup in `defer`, which usually has nothing to remove. Throwing there,
    /// even caught, made XCTest report "“swag.stop” couldn’t be removed" instead of the real error escaping an async
    /// test (the CLI was unaffected), so skip the throwing call when nothing exists (`lstat` keeps dangling links).
    func removeIfPresent(at url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return }
        do { try removeItem(at: url) } catch {}
    }
}

enum PrivateFiles {
    /// Atomically create a `0o700` per-invocation directory under `parent` using POSIX `mkdir`.
    static func createDirectory(prefix: String, in parent: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let dir = parent.appendingPathComponent(prefix + "-" + UUID().uuidString.lowercased(), isDirectory: true)
        if mkdir(dir.path, mode_t(0o700)) == 0 { return dir }
        if errno == ENOENT {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            if mkdir(dir.path, mode_t(0o700)) == 0 { return dir }
        }
        throw AgentError.message(
            "Cannot create private temporary directory at \(dir.path): \(String(cString: strerror(errno)))")
    }

    /// Atomically create a brand-new private regular file (never following symlinks) and return its open writable fd.
    static func createWritableDescriptor(at url: URL, permissions: mode_t = mode_t(0o600)) throws -> Int32 {
        let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, permissions)
        guard fd >= 0 else {
            throw AgentError.message("Cannot create private file at \(url.path): \(String(cString: strerror(errno)))")
        }
        return fd
    }

    private static func writeAndClose(_ data: Data, fd: Int32, path: String) throws {
        var fdOpen = true
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                var offset = 0
                while offset < rawBuffer.count {
                    let written = write(fd, baseAddress.advanced(by: offset), rawBuffer.count - offset)
                    if written > 0 {
                        offset += written
                    } else if written == -1 && errno == EINTR {
                        continue
                    } else {
                        throw AgentError.message("Cannot write private file at \(path): \(String(cString: strerror(errno)))")
                    }
                }
            }
            fdOpen = false
            if close(fd) != 0 {
                throw AgentError.message("Cannot close private file at \(path): \(String(cString: strerror(errno)))")
            }
        } catch {
            if fdOpen { _ = close(fd) }
            throw error
        }
    }

    /// Atomically create and populate a brand-new `0o600` regular file without `.atomic` umask downgrade races.
    static func writeFile(_ data: Data, to url: URL, permissions: mode_t = mode_t(0o600)) throws {
        let fd = try createWritableDescriptor(at: url, permissions: permissions)
        do { try writeAndClose(data, fd: fd, path: url.path) } catch {
            _ = unlink(url.path)
            throw error
        }
    }

    /// Atomically create a private temporary sibling file and rename it into place without a permissive umask window.
    static func replaceFile(_ data: Data, at url: URL, permissions: mode_t = mode_t(0o600)) throws {
        let parent = url.deletingLastPathComponent()
        let tempURL = parent.appendingPathComponent(".tmp-\(UUID().uuidString.lowercased())")
        let fd = try createWritableDescriptor(at: tempURL, permissions: permissions)
        do {
            try writeAndClose(data, fd: fd, path: tempURL.path)
            if rename(tempURL.path, url.path) != 0 {
                throw AgentError.message("Cannot replace private file at \(url.path): \(String(cString: strerror(errno)))")
            }
        } catch {
            _ = unlink(tempURL.path)
            throw error
        }
    }
}

/// Files rather than pipes avoid deadlocks when a child produces large output.
public final class CommandRunner: Sendable {
    public init() {}
    private static let captureLimit = 1_048_576

    private func createOutputFile(named name: String, in directory: URL) throws -> (url: URL, handle: FileHandle) {
        let temporary = directory.appendingPathComponent(name)
        let fd = try PrivateFiles.createWritableDescriptor(at: temporary)
        return (temporary, FileHandle(fileDescriptor: fd, closeOnDealloc: true))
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

    private func openInputDescriptor(stdinData: Data?, in directory: URL) throws -> Int32 {
        guard let stdinData else {
            let input = open("/dev/null", O_RDONLY | O_CLOEXEC)
            guard input >= 0 else { throw AgentError.message("Cannot open /dev/null") }
            return input
        }
        let temporary = directory.appendingPathComponent("stdin")
        try PrivateFiles.writeFile(stdinData, to: temporary)
        let input = open(temporary.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        let openErrno = errno
        _ = unlink(temporary.path)
        guard input >= 0 else {
            throw AgentError.message("Cannot open stdin buffer file: \(String(cString: strerror(openErrno)))")
        }
        return input
    }

    private struct SpawnedProcess {
        let pid: pid_t
        let directory: URL
        let stdoutURL: URL
        let stderrURL: URL
    }

    private struct LiveStreamDrainer {
        let callback: @Sendable (String) -> Void
        var stdoutReader: FileHandle?
        var stderrReader: FileHandle?
        var stdoutDecoder = UTF8ChunkDecoder()
        var stderrDecoder = UTF8ChunkDecoder()

        init(stdoutURL: URL, stderrURL: URL, callback: @escaping @Sendable (String) -> Void) {
            self.callback = callback
            self.stdoutReader = try? FileHandle(forReadingFrom: stdoutURL)
            self.stderrReader = try? FileHandle(forReadingFrom: stderrURL)
        }

        mutating func drain(flush: Bool = false) {
            if let stdoutReader {
                while let chunk = try? stdoutReader.read(upToCount: 16384), !chunk.isEmpty {
                    let decoded = stdoutDecoder.decode(chunk)
                    if !decoded.isEmpty { callback(decoded) }
                }
                if flush {
                    let tail = stdoutDecoder.finish()
                    if !tail.isEmpty { callback(tail) }
                }
            }
            if let stderrReader {
                while let chunk = try? stderrReader.read(upToCount: 16384), !chunk.isEmpty {
                    let decoded = stderrDecoder.decode(chunk)
                    if !decoded.isEmpty { callback(decoded) }
                }
                if flush {
                    let tail = stderrDecoder.finish()
                    if !tail.isEmpty { callback(tail) }
                }
            }
        }

        mutating func close() {
            try? stdoutReader?.close()
            try? stderrReader?.close()
            stdoutReader = nil
            stderrReader = nil
        }
    }

    private func spawnProcess(
        _ executable: String, _ arguments: [String], cwd: URL, environment: [String: String], stdinData: Data?,
        scrubSensitiveEnvironment: Bool = false
    ) throws -> SpawnedProcess {
        let directory = try PrivateFiles.createDirectory(prefix: "swag-proc")
        let stdoutFile: (url: URL, handle: FileHandle)
        let stderrFile: (url: URL, handle: FileHandle)
        let inputFD: Int32
        do {
            stdoutFile = try createOutputFile(named: "stdout", in: directory)
            do { stderrFile = try createOutputFile(named: "stderr", in: directory) } catch {
                try? stdoutFile.handle.close()
                throw error
            }
            do { inputFD = try openInputDescriptor(stdinData: stdinData, in: directory) } catch {
                try? stdoutFile.handle.close()
                try? stderrFile.handle.close()
                throw error
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        let baseEnvironment =
            scrubSensitiveEnvironment
            ? Sandbox.scrubbedEnvironment(from: ProcessInfo.processInfo.environment, allowlist: ExecutionContext.sandboxEnv)
            : ProcessInfo.processInfo.environment
        let inherited = baseEnvironment.filter { !$0.key.hasPrefix("GIT_") }
        let environmentValues = inherited.merging(environment) { _, new in new }.map { "\($0.key)=\($0.value)" }
        let argumentPointers = ([executable] + arguments).map { strdup($0) } + [nil]
        let environmentPointers = environmentValues.map { strdup($0) } + [nil]
        var pid: pid_t = 0
        let spawnResult = argumentPointers.withUnsafeBufferPointer { argv in
            environmentPointers.withUnsafeBufferPointer { envp in
                swift_agent_spawn(
                    executable, argv.baseAddress!, envp.baseAddress!, cwd.path, inputFD, stdoutFile.handle.fileDescriptor,
                    stderrFile.handle.fileDescriptor, &pid)
            }
        }
        argumentPointers.forEach { free($0) }
        environmentPointers.forEach { free($0) }
        close(inputFD)
        try? stdoutFile.handle.close()
        try? stderrFile.handle.close()
        guard spawnResult == 0 else {
            try? FileManager.default.removeItem(at: directory)
            throw AgentError.message("Cannot launch \(executable): \(String(cString: strerror(spawnResult)))")
        }
        return SpawnedProcess(pid: pid, directory: directory, stdoutURL: stdoutFile.url, stderrURL: stderrFile.url)
    }

    private func buildResult(stdoutURL: URL, stderrURL: URL, rawStatus: Int32, timedOut: Bool) throws -> CommandResult {
        let stdoutStream = try readTail(of: stdoutURL)
        let stderrStream = try readTail(of: stderrURL)
        let combined: String
        if stderrStream.text.isEmpty {
            combined = stdoutStream.text
        } else if stdoutStream.text.isEmpty {
            combined = stderrStream.text
        } else {
            combined = stdoutStream.text + (stdoutStream.text.hasSuffix("\n") ? "" : "\n") + stderrStream.text
        }
        let exitCode: Int32 = (rawStatus & 0x7f) == 0 ? (rawStatus >> 8) & 0xff : 128 + (rawStatus & 0x7f)
        return CommandResult(
            status: exitCode, output: combined, stdout: stdoutStream.text, stderr: stderrStream.text, timedOut: timedOut,
            outputTruncated: stdoutStream.truncated || stderrStream.truncated,
            outputIsUTF8: stdoutStream.isUTF8 && stderrStream.isUTF8)
    }

    public func run(
        _ executable: String, _ arguments: [String], cwd: URL, timeout: TimeInterval = 1800,
        environment: [String: String] = [:], cancellable: Bool = true, streamOutput: Bool = false, stdinData: Data? = nil,
        scrubSensitiveEnvironment: Bool = false
    ) throws -> CommandResult {
        let spawned = try spawnProcess(
            executable, arguments, cwd: cwd, environment: environment, stdinData: stdinData,
            scrubSensitiveEnvironment: scrubSensitiveEnvironment)
        defer { try? FileManager.default.removeItem(at: spawned.directory) }
        let pid = spawned.pid
        let outputCallback = streamOutput ? ExecutionContext.onOutput : nil
        var drainer = outputCallback.map {
            LiveStreamDrainer(stdoutURL: spawned.stdoutURL, stderrURL: spawned.stderrURL, callback: $0)
        }
        defer { drainer?.close() }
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
            drainer?.drain()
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
        drainer?.drain(flush: true)
        return try buildResult(stdoutURL: spawned.stdoutURL, stderrURL: spawned.stderrURL, rawStatus: status, timedOut: expired)
    }

    /// Non-blocking Swift Concurrency subprocess execution using event-driven exit/timer sources.
    public func runAsync(
        _ executable: String, _ arguments: [String], cwd: URL, timeout: TimeInterval = 1800,
        environment: [String: String] = [:], cancellable: Bool = true, streamOutput: Bool = false, stdinData: Data? = nil,
        scrubSensitiveEnvironment: Bool = false
    ) async throws -> CommandResult {
        let spawned = try spawnProcess(
            executable, arguments, cwd: cwd, environment: environment, stdinData: stdinData,
            scrubSensitiveEnvironment: scrubSensitiveEnvironment)
        let pid = spawned.pid
        let outputCallback = streamOutput ? ExecutionContext.onOutput : nil
        let stopFile = ExecutionContext.stopFile
        let isRequested = ExecutionContext.isRequested
        let notifier = ExecutionContext.cancellationNotifier
        let queue = DispatchQueue(label: "swag.process.\(pid)", qos: .userInitiated)

        final class ProcessMonitor: @unchecked Sendable {
            let pid: pid_t
            let directory: URL
            let stdoutURL: URL
            let stderrURL: URL
            let runner: CommandRunner
            let deadline: TimeInterval
            let cancellable: Bool
            let hasOutputCallback: Bool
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
            var drainer: LiveStreamDrainer?
            var continuation: CheckedContinuation<CommandResult, Error>?
            var cancelToken: UUID?

            init(
                pid: pid_t, directory: URL, stdoutURL: URL, stderrURL: URL, runner: CommandRunner, deadline: TimeInterval,
                cancellable: Bool, outputCallback: (@Sendable (String) -> Void)?, stopFile: URL?,
                isRequested: @escaping @Sendable () -> Bool, notifier: CancellationNotifier?, queue: DispatchQueue
            ) {
                self.pid = pid
                self.directory = directory
                self.stdoutURL = stdoutURL
                self.stderrURL = stderrURL
                self.runner = runner
                self.deadline = deadline
                self.cancellable = cancellable
                self.hasOutputCallback = outputCallback != nil
                self.stopFile = stopFile
                self.isRequested = isRequested
                self.notifier = notifier
                self.queue = queue
                self.drainer = outputCallback.map {
                    LiveStreamDrainer(stdoutURL: stdoutURL, stderrURL: stderrURL, callback: $0)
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
                drainer?.drain(flush: true)
                drainer?.close()
                drainer = nil
                let continuation = self.continuation
                self.continuation = nil
                defer { try? FileManager.default.removeItem(at: directory) }
                if let error {
                    continuation?.resume(throwing: error)
                    return
                }
                do {
                    let result = try runner.buildResult(
                        stdoutURL: stdoutURL, stderrURL: stderrURL, rawStatus: status ?? 0, timedOut: expired)
                    continuation?.resume(returning: result)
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
                let intervalMs = hasOutputCallback ? 25 : 50
                timer.schedule(deadline: .now(), repeating: .milliseconds(intervalMs))
                timer.setEventHandler { self.checkProcess() }
                self.timer = timer
                timer.resume()
                if cancellable && (taskCancelled || pendingCancel) { beginTermination(timedOut: false) }
                checkProcess()
            }

            func checkProcess() {
                guard !finished else { return }
                drainer?.drain()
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
            pid: pid, directory: spawned.directory, stdoutURL: spawned.stdoutURL, stderrURL: spawned.stderrURL, runner: self,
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
