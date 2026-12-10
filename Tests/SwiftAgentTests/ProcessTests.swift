import XCTest
@testable import SwiftAgentKit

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
}
