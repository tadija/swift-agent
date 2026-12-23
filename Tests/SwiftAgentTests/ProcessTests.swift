import Synchronization
import XCTest
@testable import SwiftAgentKit
#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

final class ProcessTests: XCTestCase {
    override func invokeTest() { ExecutionContext.$isRequested.withValue({ CLISignals.requested != 0 }) { super.invokeTest() } }
    private var directory: URL!
    private let commands = CommandRunner()

    override func setUpWithError() throws {
        CLISignals.requested = 0
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        CLISignals.requested = 0
        try FileManager.default.removeItem(at: directory)
    }

    func testOutputTruncationFlagAtCaptureLimit() throws {
        let commands = CommandRunner()
        let limit = 1_048_576
        for size in [limit, limit + 1] {
            let result = try commands.run(
                "/bin/sh", ["-c", "head -c \(size) /dev/zero"], cwd: FileManager.default.temporaryDirectory)

            XCTAssertEqual(result.status, 0)
            XCTAssertFalse(result.timedOut)
            XCTAssertEqual(result.output.utf8.count, limit)
            XCTAssertEqual(result.outputTruncated, size > limit)
            XCTAssertTrue(result.outputIsUTF8)
        }
    }

    func testInvalidUTF8IsFlaggedDespiteReplacementDecoding() throws {
        let result = try CommandRunner().run(
            "/bin/sh", ["-c", "printf 'before\\377after'"], cwd: FileManager.default.temporaryDirectory)

        XCTAssertEqual(result.status, 0)
        XCTAssertFalse(result.timedOut)
        XCTAssertFalse(result.outputTruncated)
        XCTAssertFalse(result.outputIsUTF8)
        XCTAssertEqual(result.output, "before\u{FFFD}after")
    }

    func testStopMarkerCancelsActiveCommand() throws {
        let marker = directory.appendingPathComponent("stop")
        try Data().write(to: marker)

        let start = Date()
        _ = try ExecutionContext.$stopFile.withValue(marker) {
            try commands.run("/bin/sh", ["-c", "sleep 30"], cwd: directory)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testBackgroundChildrenCannotOutliveCommand() throws {
        let marker = directory.appendingPathComponent("leaked")
        let result = try commands.run("/bin/sh", ["-c", "(sleep 0.4; touch leaked) & exit 0"], cwd: directory)
        XCTAssertEqual(result.status, 0)
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testTimeoutStopsCommand() throws {
        let start = Date()
        let result = try commands.run("/bin/sh", ["-c", "sleep 30"], cwd: directory, timeout: 0.05)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testSeparateStdoutAndStderrCapture() throws {
        let result = try commands.run("/bin/sh", ["-c", "printf 'out-line\\n'; printf 'err-warning\\n' >&2"], cwd: directory)
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout, "out-line\n")
        XCTAssertEqual(result.stderr, "err-warning\n")
        XCTAssertTrue(result.output.contains("out-line\n"))
        XCTAssertTrue(result.output.contains("err-warning\n"))
    }

    func testStreamOutputReceivesLiveStdoutAndStderrChunks() throws {
        let collected = Mutex("")
        let result = try ExecutionContext.$onOutput.withValue({ chunk in collected.withLock { $0 += chunk } }) {
            try commands.run(
                "/bin/sh", ["-c", "printf 'first\\n'; sleep 0.05; printf 'second\\n' >&2"], cwd: directory, streamOutput: true)
        }
        XCTAssertEqual(result.status, 0)
        let text = collected.withLock { $0 }
        XCTAssertTrue(text.contains("first\n"))
        XCTAssertTrue(text.contains("second\n"))
    }

    func testCancellationNotifierWakesWaitingCommandPromptly() throws {
        let notifier = CancellationNotifier()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { notifier.cancel() }
        let start = ProcessInfo.processInfo.systemUptime
        _ = try ExecutionContext.$cancellationNotifier.withValue(notifier) {
            try commands.run("/bin/sh", ["-c", "sleep 30"], cwd: directory, timeout: 10)
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2.0)
    }

    func testRunAsyncStreamsAndRespondsToTaskCancellation() async throws {
        let dir = directory!
        let output = try await commands.runAsync("/bin/sh", ["-c", "printf 'async-ok\\n'"], cwd: dir, timeout: 5)
        XCTAssertEqual(output.status, 0)
        XCTAssertEqual(output.stdout, "async-ok\n")

        let start = ProcessInfo.processInfo.systemUptime
        let runner = commands
        let task = Task { try await runner.runAsync("/bin/sh", ["-c", "sleep 30"], cwd: dir, timeout: 10) }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        _ = try await task.value
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2.0)
    }

    func testRunAsyncHandlesPreCancelledTaskWithoutHanging() async throws {
        let dir = directory!
        let runner = commands
        for command in ["true", "sleep 30"] {
            let start = ProcessInfo.processInfo.systemUptime
            let task = Task {
                while !Task.isCancelled { await Task.yield() }
                return try await runner.runAsync("/bin/sh", ["-c", command], cwd: dir, timeout: 10)
            }
            task.cancel()
            _ = try await task.value
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2.0, command)
        }
    }

    func testSpawnedChildResetsIgnoredTermSignalToDefault() throws {
        let previous = signal(SIGTERM, SIG_IGN)
        defer { _ = signal(SIGTERM, previous) }
        let notifier = CancellationNotifier()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { notifier.cancel() }
        let start = ProcessInfo.processInfo.systemUptime
        let result = try ExecutionContext.$cancellationNotifier.withValue(notifier) {
            try commands.run("/bin/sh", ["-c", "exec sleep 30"], cwd: directory, timeout: 10)
        }
        // If SIG_IGN leaked into the child, CommandRunner would wait the full 1s grace period and SIGKILL (128+9).
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.8)
        XCTAssertEqual(result.status, 128 + SIGTERM)
    }

    func testStdinDataPipesPromptBytesToSyncAndAsyncSubprocesses() async throws {
        let payload = Data("hello from stdin\nsecond line\n".utf8)
        let syncResult = try commands.run("/bin/cat", [], cwd: directory, stdinData: payload)
        XCTAssertEqual(syncResult.status, 0)
        XCTAssertEqual(syncResult.stdout, "hello from stdin\nsecond line\n")

        let asyncResult = try await commands.runAsync("/bin/cat", [], cwd: directory, stdinData: payload)
        XCTAssertEqual(asyncResult.status, 0)
        XCTAssertEqual(asyncResult.stdout, "hello from stdin\nsecond line\n")
    }

    func testUTF8ChunkDecoderPreservesSplitMultiByteCharacters() throws {
        let original = "prefix 🌍 café 日本語 suffix"
        let bytes = Array(original.utf8)
        var decoder = UTF8ChunkDecoder()
        var reconstructed = ""
        // Feed 1 byte at a time so every multi-byte UTF-8 scalar straddles chunk boundaries.
        for byte in bytes { reconstructed += decoder.decode(Data([byte])) }
        reconstructed += decoder.finish()
        XCTAssertEqual(reconstructed, original)
        XCTAssertFalse(reconstructed.contains("\u{FFFD}"))

        // Verify live CommandRunner streaming across 16 KiB boundaries preserves multi-byte UTF-8.
        let chunk = String(repeating: "a", count: 16_382) + "🌍" + String(repeating: "b", count: 100)
        let streamed = Mutex("")
        let result = try ExecutionContext.$onOutput.withValue({ part in streamed.withLock { $0 += part } }) {
            try commands.run("/bin/cat", [], cwd: directory, streamOutput: true, stdinData: Data(chunk.utf8))
        }
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(streamed.withLock { $0 }, chunk)
    }

    func testPrivateFilesEnforcesStrictPermissionsAndRejectsExistingOrSymlinkTargets() throws {
        let nestedParent = directory.appendingPathComponent("missing-parent/sub")
        let privateDir = try PrivateFiles.createDirectory(prefix: "swag-private", in: nestedParent)
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: privateDir.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        let payload = Data("sensitive prompt payload\n".utf8)
        let file = privateDir.appendingPathComponent("prompt.md")
        try PrivateFiles.writeFile(payload, to: file)
        XCTAssertEqual(try Data(contentsOf: file), payload)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let emptyFile = privateDir.appendingPathComponent("empty")
        try PrivateFiles.writeFile(Data(), to: emptyFile)
        XCTAssertEqual(try Data(contentsOf: emptyFile), Data())
        let emptyAttrs = try FileManager.default.attributesOfItem(atPath: emptyFile.path)
        XCTAssertEqual((emptyAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        XCTAssertThrowsError(try PrivateFiles.writeFile(Data("overwrite".utf8), to: file))

        let linkTarget = privateDir.appendingPathComponent("dangling-target")
        let symlink = privateDir.appendingPathComponent("symlink-file")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: linkTarget)
        XCTAssertThrowsError(try PrivateFiles.writeFile(Data("through-link".utf8), to: symlink))
        XCTAssertFalse(FileManager.default.fileExists(atPath: linkTarget.path))
    }

    func testCommandRunnerUnlinksStdinFileBeforeChildExecutes() async throws {
        let payload = Data("ephemeral stdin bytes".utf8)
        let script = "cat"
        let syncResult = try commands.run("/bin/sh", ["-c", script], cwd: directory, stdinData: payload)
        XCTAssertEqual(syncResult.status, 0)
        XCTAssertEqual(syncResult.stdout, "ephemeral stdin bytes")

        let emptyResult = try await commands.runAsync("/bin/sh", ["-c", script], cwd: directory, stdinData: Data())
        XCTAssertEqual(emptyResult.status, 0)
        XCTAssertEqual(emptyResult.stdout, "")

        XCTAssertThrowsError(try commands.run("/nonexistent-swag-binary-check", [], cwd: directory, stdinData: payload))
    }

    func testPrivateFilesReplaceFileAtomicallyWritesPrivatePermissionsAndDoesNotFollowSymlinks() throws {
        let target = directory.appendingPathComponent("state.json")
        try Data("public".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)

        try PrivateFiles.replaceFile(Data("private".utf8), at: target)
        XCTAssertEqual(try Data(contentsOf: target), Data("private".utf8))
        let attrs = try FileManager.default.attributesOfItem(atPath: target.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let script = directory.appendingPathComponent("run.sh")
        try PrivateFiles.replaceFile(Data("#!/bin/sh\n".utf8), at: script, permissions: mode_t(0o700))
        let scriptAttrs = try FileManager.default.attributesOfItem(atPath: script.path)
        XCTAssertEqual((scriptAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        let external = directory.appendingPathComponent("external.txt")
        try Data("untouched".utf8).write(to: external)
        let link = directory.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        try PrivateFiles.replaceFile(Data("replaced".utf8), at: link)
        XCTAssertEqual(try Data(contentsOf: external), Data("untouched".utf8))
        XCTAssertEqual(try Data(contentsOf: link), Data("replaced".utf8))
        let linkAttrs = try FileManager.default.attributesOfItem(atPath: link.path)
        XCTAssertEqual(linkAttrs[.type] as? FileAttributeType, .typeRegular)
        XCTAssertEqual((linkAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testCLISignalsInstallUsesPersistentSigaction() throws {
        var previousInt = sigaction()
        var previousTerm = sigaction()
        XCTAssertEqual(sigaction(SIGINT, nil, &previousInt), 0)
        XCTAssertEqual(sigaction(SIGTERM, nil, &previousTerm), 0)
        defer {
            _ = sigaction(SIGINT, &previousInt, nil)
            _ = sigaction(SIGTERM, &previousTerm, nil)
            CLISignals.requested = 0
        }

        CLISignals.requested = SIGTERM
        CLISignals.install()
        XCTAssertEqual(CLISignals.requested, 0)

        for sig in [SIGINT, SIGTERM] {
            var current = sigaction()
            XCTAssertEqual(sigaction(sig, nil, &current), 0)
            let flags = UInt32(bitPattern: current.sa_flags)
            XCTAssertEqual(flags & UInt32(truncatingIfNeeded: SA_RESETHAND), 0)
            // Preserve legacy signal() semantics: interrupted syscalls restart instead of surfacing EINTR.
            XCTAssertNotEqual(flags & UInt32(truncatingIfNeeded: SA_RESTART), 0)
            let handler: (@convention(c) (Int32) -> Void)?
            #if os(Linux)
                handler = current.__sigaction_handler.sa_handler
            #else
                handler = current.__sigaction_u.__sa_handler
            #endif
            let sigDfl: (@convention(c) (Int32) -> Void)? = SIG_DFL
            let sigIgn: (@convention(c) (Int32) -> Void)? = SIG_IGN
            XCTAssertNotEqual(unsafeBitCast(handler, to: UInt.self), unsafeBitCast(sigDfl, to: UInt.self))
            XCTAssertNotEqual(unsafeBitCast(handler, to: UInt.self), unsafeBitCast(sigIgn, to: UInt.self))
        }
    }

    #if os(macOS)
        func testSpawnedChildDoesNotInheritExtraDescriptorsOnMacOS() throws {
            let probe = directory.appendingPathComponent("secret-fd.txt")
            let fd = open(probe.path, O_CREAT | O_RDWR, mode_t(0o600))
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { close(fd) }
            XCTAssertEqual(fcntl(fd, F_SETFD, 0), 0)

            let result = try commands.run(
                "/bin/sh", ["-c", "if ( : <&\(fd) ) 2>/dev/null; then printf LEAKED; else printf CLOSED; fi"], cwd: directory)
            XCTAssertEqual(result.status, 0)
            XCTAssertEqual(result.stdout, "CLOSED")
        }
    #endif
}
