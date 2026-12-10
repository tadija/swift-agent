import XCTest
@testable import SwiftAgentKit

final class ReviewExecutionTests: RepositoryTestCase {
    func testAcceptanceUsesVerifiedCandidateAndRecordsReview() throws {
        var config = Configuration(agent: .testAgent)
        config.verification = ["test \"$(cat value.txt)\" = after"]
        config.baseline = []
        var events: [ExecutionEvent] = []
        let reviewer = FakeHarness { cwd in
            XCTAssertEqual(try String(contentsOf: cwd.appendingPathComponent("value.txt"), encoding: .utf8), "after\n")
            XCTAssertFalse(FileManager.default.fileExists(atPath: cwd.appendingPathComponent(".git").path))
            return CommandResult(
                status: 0, output: #"{"accepted":true,"reason":"The fix meets the mission and checks pass."}"#, timedOut: false)
        }
        let record = try Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "after\n", at: cwd)
                return self.success()
            }, dataDirectory: data, reviewer: reviewer, onEvent: { events.append($0) })
        XCTAssertEqual(record.outcome, "committed", record.detail ?? "")
        XCTAssertEqual(record.review?.outcome, "accepted")
        XCTAssertEqual(record.checks.count, 1)
        let types = events.map(\.type)
        XCTAssertLessThan(
            try XCTUnwrap(types.firstIndex(of: .verificationFinished)), try XCTUnwrap(types.firstIndex(of: .reviewStarted)))
        XCTAssertLessThan(
            try XCTUnwrap(types.firstIndex(of: .reviewFinished)), try XCTUnwrap(types.firstIndex(of: .deliveryFinished)))
        XCTAssertEqual(types.first, .runStarted)
        XCTAssertEqual(types.last, .runFinished)
        XCTAssertEqual(Set(events.map(\.sessionID)).count, 1)
        let history = try Runner(agent: .testAgent).history(at: checkout, dataDirectory: data)
        XCTAssertEqual(history.first?.review?.outcome, "accepted")
    }

    func testRejectionFailureAndReviewerEditsNeverDeliver() throws {
        for kind in ["reject", "exit", "malformed", "edits", "timeout", "cancel"] {
            var config = Configuration(agent: .testAgent)
            config.verification = []
            let reviewer = FakeHarness { cwd in
                if kind == "edits" { try self.write("value.txt", "reviewer edit", at: cwd) }
                if kind == "cancel" { CLISignals.requested = SIGTERM }
                let output = kind == "malformed" ? "looks good" : "{\"accepted\":\(kind != "reject"),\"reason\":\"Reviewed\"}"
                return CommandResult(status: kind == "exit" ? 1 : 0, output: output, timedOut: kind == "timeout")
            }
            let record = try Runner(agent: .testAgent).run(
                at: checkout, configuration: config,
                harness: FakeHarness { cwd in
                    try self.write("value.txt", "candidate", at: cwd)
                    return self.success()
                }, dataDirectory: data, reviewer: reviewer)
            let expected =
                kind == "reject"
                ? "review_rejected" : (kind == "timeout" ? "timed_out" : (kind == "cancel" ? "cancelled" : "review_failed"))
            XCTAssertEqual(record.outcome, expected, record.detail ?? "")
            XCTAssertNil(record.commit)
            XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "before\n")
            XCTAssertNotNil(record.review)
            CLISignals.requested = 0
        }
    }

    func testVerificationFailureDoesNotInvokeReviewer() throws {
        var config = Configuration(agent: .testAgent)
        config.verification = ["false"]
        let record = try Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "candidate", at: cwd)
                return self.success()
            }, dataDirectory: data,
            reviewer: FakeHarness { _ in
                XCTFail("Reviewer must not bypass failed verification")
                return self.success()
            })
        XCTAssertEqual(record.outcome, "verification_failed")
        XCTAssertNil(record.review)
    }

    func testIOReviewerReceivesIgnoredSourceMaterial() throws {
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent("input"), withIntermediateDirectories: true)
        try write("input/source.txt", "Original source")
        try write(".gitignore", "input/\n")
        var config = Configuration(agent: .testAgent)
        config.mode = .io
        config.mission.name = "release-notes"
        config.baseline = []
        config.verification = ["test -s output/release-notes.md"]
        let record = try Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("output/release-notes.md", "Release notes", at: cwd)
                return self.success()
            }, dataDirectory: data,
            reviewer: FakeHarness { cwd in
                XCTAssertEqual(
                    try String(contentsOf: cwd.appendingPathComponent("input/source.txt"), encoding: .utf8), "Original source")
                XCTAssertEqual(
                    try String(contentsOf: cwd.appendingPathComponent("output/release-notes.md"), encoding: .utf8),
                    "Release notes")
                return CommandResult(status: 0, output: #"{"accepted":true,"reason":"Matches source"}"#, timedOut: false)
            })
        XCTAssertEqual(record.outcome, "committed", record.detail ?? "")
    }

    func testOrdinaryRejectionLeavesExecutorEditsButNotReviewerEdits() throws {
        try FileManager.default.removeItem(at: checkout.appendingPathComponent(".git"))
        var config = Configuration(agent: .testAgent)
        config.delivery = .local
        config.verification = []
        let record = try Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "executor", at: cwd)
                return self.success()
            }, dataDirectory: data,
            reviewer: FakeHarness { cwd in
                try self.write("value.txt", "reviewer", at: cwd)
                return CommandResult(status: 0, output: #"{"accepted":true,"reason":"Good"}"#, timedOut: false)
            })
        XCTAssertEqual(record.outcome, "review_failed")
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "executor")
    }

    func testReviewerDecodesFencedAndProseWrappedVerdictsIgnoringStderr() throws {
        let fenced = """
            Here is my review:
            ```json
            {"accepted": true, "reason": "Verified fenced verdict"}
            ```
            """
        let embedded = #"Note: everything checked. {"accepted":false,"reason":"Missing edge case"}"#
        XCTAssertTrue(try Runner.decodeVerdict(from: fenced).accepted)
        let decoded = try Runner.decodeVerdict(from: embedded)
        XCTAssertFalse(decoded.accepted)
        XCTAssertEqual(decoded.reason, "Missing edge case")

        var config = Configuration(agent: .testAgent)
        config.verification = []
        let record = try Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "after\n", at: cwd)
                return CommandResult(
                    status: 0, output: "Update value\nwarning: stderr noise", stdout: "Update value\n",
                    stderr: "warning: stderr noise", timedOut: false)
            }, dataDirectory: data,
            reviewer: FakeHarness { _ in
                CommandResult(
                    status: 0, output: fenced + "\ndeprecation warning on stderr\n", stdout: fenced,
                    stderr: "deprecation warning on stderr\n", timedOut: false)
            })
        XCTAssertEqual(record.outcome, "committed", record.detail ?? "")
        XCTAssertEqual(record.review?.reason, "Verified fenced verdict")
        XCTAssertEqual(try git(["log", "-1", "--format=%s", record.branch]), "swag: Update value")
    }
}
