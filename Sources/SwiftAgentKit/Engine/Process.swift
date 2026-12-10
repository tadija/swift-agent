import Foundation
import ProcessSupport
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

public enum ExecutionContext {
    @TaskLocal static var stopFile: URL?
    @TaskLocal static var isRequested: @Sendable () -> Bool = { false }
    public static var isCancellationRequested: Bool {
        Task.isCancelled || isRequested() || stopFile.map { FileManager.default.fileExists(atPath: $0.path) } == true
    }
    static func remaining(until deadline: TimeInterval) throws -> TimeInterval {
        if isCancellationRequested { throw AgentError.cancelled }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { throw AgentError.timedOut }
        return remaining
    }

}

public struct CommandResult {
    public let status: Int32
    public let output: String
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool
    public let outputTruncated: Bool
    public let outputIsUTF8: Bool
    public init(
        status: Int32, output: String, stdout: String? = nil, stderr: String = "", timedOut: Bool,
        outputTruncated: Bool = false, outputIsUTF8: Bool = true
    ) {
        self.status = status
        self.output = output
        self.stdout = stdout ?? output
        self.stderr = stderr
        self.timedOut = timedOut
        self.outputTruncated = outputTruncated
        self.outputIsUTF8 = outputIsUTF8
    }
}

/// Files rather than pipes avoid deadlocks when a child produces large output.
public final class CommandRunner {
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
        environment: [String: String] = [:], cancellable: Bool = true
    ) throws -> CommandResult {
        let stdoutFile = try createOutputFile()
        defer { try? FileManager.default.removeItem(at: stdoutFile.url) }
        defer { try? stdoutFile.handle.close() }
        let stderrFile = try createOutputFile()
        defer { try? FileManager.default.removeItem(at: stderrFile.url) }
        defer { try? stderrFile.handle.close() }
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
        var pollInterval: TimeInterval = 0.001
        while true {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid { break }
            if waited == -1 {
                if errno == EINTR { continue }
                throw AgentError.message("Cannot wait for child process")
            }
            if ProcessInfo.processInfo.systemUptime >= deadline || (cancellable && ExecutionContext.isCancellationRequested) {
                expired = ProcessInfo.processInfo.systemUptime >= deadline
                kill(-pid, SIGTERM)
                let grace = ProcessInfo.processInfo.systemUptime + 1
                var reaped = false
                while ProcessInfo.processInfo.systemUptime < grace {
                    if waitpid(pid, &status, WNOHANG) == pid {
                        reaped = true;
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.02)
                }
                kill(-pid, SIGKILL)
                if !reaped { while waitpid(pid, &status, 0) == -1 && errno == EINTR {} }
                break
            }
            // Reap short Git commands promptly; back off for long harness/test runs.
            Thread.sleep(forTimeInterval: pollInterval)
            pollInterval = min(pollInterval * 2, 0.02)
        }
        // Clean up ordinary background children even after the main command exited.
        kill(-pid, SIGKILL)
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
}
