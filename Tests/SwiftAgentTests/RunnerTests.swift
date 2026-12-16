import XCTest
@testable import SwiftAgentKit

final class RunnerTests: RepositoryTestCase {
    func testScheduleLifecyclePreservesRepository() async throws {
        let scheduler = try Scheduler(dataDirectory: data)
        let schedule = try scheduler.add(repository: checkout, executable: "/usr/local/bin/swag", at: "00:00", duration: "4h")
        XCTAssertEqual(try scheduler.list().map(\.id), [schedule.id])
        let script = try String(contentsOf: scheduler.directory.appendingPathComponent(schedule.id + ".sh"), encoding: .utf8)
        XCTAssertFalse(script.contains("--count"))
        XCTAssertTrue(script.contains("--duration '4h'"))
        XCTAssertTrue(script.contains(checkout.path))
        XCTAssertThrowsError(try scheduler.remove("../unknown"))
        try scheduler.remove(schedule.id)
        XCTAssertTrue(try scheduler.list().isEmpty)
        XCTAssertEqual(try git(["status", "--porcelain"]), "")
    }

    func testScheduleRemoveUnloadsInstalledNativeTimerAndPreservesFilesOnUnloadFailure() throws {
        let scheduler = try Scheduler(dataDirectory: data)
        let schedule = try scheduler.add(repository: checkout, executable: "/usr/local/bin/swag", at: "03:00", duration: "1h")
        #if os(macOS)
            var failedCalls: [(String, [String])] = []
            XCTAssertThrowsError(
                try scheduler.remove(schedule.id) { exe, args in
                    failedCalls.append((exe, args))
                    if args.first == "print" { return CommandResult(status: 0, output: "loaded", timedOut: false) }
                    return CommandResult(status: 1, output: "bootout failed", timedOut: false)
                })
            XCTAssertEqual(failedCalls.map(\.1.first), ["print", "bootout"])
            XCTAssertEqual(try scheduler.list().map(\.id), [schedule.id])

            var successCalls: [(String, [String])] = []
            try scheduler.remove(schedule.id) { exe, args in
                successCalls.append((exe, args))
                return CommandResult(status: 0, output: "", timedOut: false)
            }
            XCTAssertEqual(successCalls.map(\.1.first), ["print", "bootout"])
            XCTAssertTrue(try scheduler.list().isEmpty)
        #else
            try scheduler.remove(schedule.id) { _, _ in CommandResult(status: 0, output: "", timedOut: false) }
            XCTAssertTrue(try scheduler.list().isEmpty)
        #endif
    }

    func testScheduleSupportsWeekdayFiltersStatusAndLogs() throws {
        XCTAssertEqual(try Scheduler.parseDays("mon-fri"), ["mon", "tue", "wed", "thu", "fri"])
        XCTAssertEqual(try Scheduler.parseDays("weekdays"), ["mon", "tue", "wed", "thu", "fri"])
        XCTAssertEqual(try Scheduler.parseDays("weekends"), ["sun", "sat"])
        XCTAssertNil(try Scheduler.parseDays("daily"))
        XCTAssertThrowsError(try Scheduler.parseDays("funday"))

        let scheduler = try Scheduler(dataDirectory: data)
        let schedule = try scheduler.add(
            repository: checkout, executable: "/usr/local/bin/swag", at: "04:15", duration: "1h", days: "mon,wed,fri")
        XCTAssertEqual(schedule.days, ["mon", "wed", "fri"])
        #if os(macOS)
            let plistData = try Data(contentsOf: scheduler.directory.appendingPathComponent(schedule.id + ".plist"))
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
            let intervals = try XCTUnwrap(plist["StartCalendarInterval"] as? [[String: Int]])
            XCTAssertEqual(intervals.map { $0["Weekday"] }, [1, 3, 5])
        #else
            let timer = try String(
                contentsOf: scheduler.directory.appendingPathComponent("swag-\(schedule.id).timer"), encoding: .utf8)
            XCTAssertTrue(timer.contains("OnCalendar=Mon,Wed,Fri *-*-* 04:15:00"))
        #endif

        let logURL = scheduler.directory.appendingPathComponent(schedule.id + ".log")
        try Data("line1\nline2\nline3\n".utf8).write(to: logURL)
        XCTAssertEqual(try scheduler.logs(schedule.id, tail: 2), "line2\nline3")
        XCTAssertEqual(try scheduler.logs(schedule.id), "line1\nline2\nline3\n")

        let statuses = try scheduler.status(id: schedule.id) { _, _ in CommandResult(status: 0, output: "ok", timedOut: false) }
        XCTAssertEqual(statuses.count, 1)
        XCTAssertEqual(statuses[0].schedule, "mon,wed,fri 04:15")
        XCTAssertTrue(statuses[0].logExists)
        XCTAssertGreaterThan(statuses[0].logBytes, 0)
        try scheduler.remove(schedule.id) { _, _ in CommandResult(status: 0, output: "", timedOut: false) }
    }

    func testScheduleAddWithRunOptionsPopulatesScriptAndMetadata() async throws {
        let scheduler = try Scheduler(dataDirectory: data)
        let schedule = try scheduler.add(
            repository: checkout, executable: "/usr/local/bin/swag", at: "02:30", duration: "2h", mission: "documentation",
            count: 5, mode: .standard, delivery: .git, harness: "codex")
        XCTAssertEqual(schedule.mission, "documentation")
        XCTAssertEqual(schedule.count, 5)
        XCTAssertEqual(schedule.mode, .standard)
        XCTAssertEqual(schedule.delivery, .git)
        XCTAssertEqual(schedule.harness, "codex")
        let script = try String(contentsOf: scheduler.directory.appendingPathComponent(schedule.id + ".sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("--mission 'documentation'"))
        XCTAssertTrue(script.contains("--count '5'"))
        XCTAssertTrue(script.contains("--mode 'standard'"))
        XCTAssertTrue(script.contains("--delivery 'git'"))
        XCTAssertTrue(script.contains("--harness 'codex'"))
        try scheduler.remove(schedule.id)
        for harness in ["", " ", "codex,", "codex, ,claude"] {
            XCTAssertThrowsError(
                try scheduler.add(
                    repository: checkout, executable: "/usr/local/bin/swag", at: "02:30", duration: "2h", harness: harness))
        }
        XCTAssertTrue(try scheduler.list().isEmpty)
    }

    func testScheduleNeverEmbedsAPIKeysAndSourcesEnvFilesAtRuntime() async throws {
        setenv("OPENAI_API_KEY", "sk-secret-do-not-embed", 1)
        setenv("ANTHROPIC_API_KEY", "sk-ant-secret-do-not-embed", 1)
        setenv("GOOGLE_API_KEY", "AIzaSecretDoNotEmbed", 1)
        defer {
            unsetenv("OPENAI_API_KEY")
            unsetenv("ANTHROPIC_API_KEY")
            unsetenv("GOOGLE_API_KEY")
        }
        let scheduler = try Scheduler(dataDirectory: data)
        let defaultSchedule = try scheduler.add(
            repository: checkout, executable: "/usr/local/bin/swag", at: "01:00", duration: "1h")
        let defaultScript = try String(
            contentsOf: scheduler.directory.appendingPathComponent(defaultSchedule.id + ".sh"), encoding: .utf8)
        XCTAssertFalse(defaultScript.contains("sk-secret-do-not-embed"))
        XCTAssertFalse(defaultScript.contains("sk-ant-secret-do-not-embed"))
        XCTAssertFalse(defaultScript.contains("AIzaSecretDoNotEmbed"))
        XCTAssertFalse(defaultScript.contains("OPENAI_API_KEY="))
        XCTAssertTrue(defaultScript.contains("if [ -f "))
        XCTAssertTrue(defaultScript.contains("/env'"))
        try scheduler.remove(defaultSchedule.id)

        let customEnv = data.appendingPathComponent("runtime.env").path
        let explicitSchedule = try scheduler.add(
            repository: checkout, executable: "/usr/local/bin/swag", at: "01:30", duration: "1h", envFile: customEnv)
        XCTAssertEqual(explicitSchedule.envFile, customEnv)
        let explicitScript = try String(
            contentsOf: scheduler.directory.appendingPathComponent(explicitSchedule.id + ".sh"), encoding: .utf8)
        XCTAssertTrue(explicitScript.contains("if [ ! -f '\(customEnv)' ]"))
        XCTAssertTrue(explicitScript.contains(". '\(customEnv)'"))

        var invoked: [(String, [String])] = []
        try await scheduler.installAsync(explicitSchedule.id) { exe, args in
            invoked.append((exe, args))
            return CommandResult(status: 0, output: "", timedOut: false)
        }
        let asyncStatuses = try await scheduler.statusAsync(id: explicitSchedule.id) { _, _ in
            CommandResult(status: 0, output: "", timedOut: false)
        }
        XCTAssertEqual(asyncStatuses.count, 1)
        try await scheduler.uninstallAsync(explicitSchedule.id) { exe, args in
            invoked.append((exe, args))
            return CommandResult(status: 0, output: "", timedOut: false)
        }
        #if os(macOS)
            XCTAssertEqual(invoked.count, 2)
            XCTAssertEqual(invoked[0].0, "/bin/launchctl")
            XCTAssertEqual(invoked[0].1.first, "bootstrap")
            XCTAssertEqual(invoked[1].0, "/bin/launchctl")
            XCTAssertEqual(invoked[1].1.first, "bootout")
        #else
            XCTAssertGreaterThanOrEqual(invoked.count, 3)
        #endif
        try await scheduler.removeAsync(explicitSchedule.id) { _, _ in CommandResult(status: 1, output: "", timedOut: false) }
    }
    func testExpiredDeadlineDoesNotInvokeHarness() async throws {
        let config = try Configuration.load(workspace: Workspace(at: checkout), agent: .testAgent)
        let records = try await Runner(agent: .testAgent).execute(
            RunRequest(
                directory: checkout, configuration: config, dataDirectory: data, deadline: Date(timeIntervalSinceNow: -1)),
            harnesses: [
                FakeHarness { _ in
                    XCTFail("Expired session invoked harness");
                    return self.success()
                }
            ]
        ).records
        XCTAssertTrue(records.isEmpty)
        try assertNoCommit()
    }
    func testStopWithoutActiveSessionIsRejected() async throws {
        XCTAssertThrowsError(try Runner(agent: .testAgent).stop(at: checkout))
    }

    func testSessionStopsAtSaturation() async throws {
        var config = try Configuration.load(workspace: Workspace(at: checkout), agent: .testAgent)
        config.limits.maxIterations = 100
        let records = try await Runner(agent: .testAgent).execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: [FakeHarness(action: { _ in self.success() })]
        ).records
        XCTAssertEqual(records.count, 2)
        XCTAssertTrue(records.allSatisfy { $0.outcome == .noCandidate })
        try assertNoCommit()
    }

    func testSessionCountUsesFreshWorktrees() async throws {
        var config = try Configuration.load(workspace: Workspace(at: checkout), agent: .testAgent)
        config.limits.maxIterations = 2
        var seen: Set<URL> = []
        let records = try await Runner(agent: .testAgent).execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: [
                FakeHarness(action: { cwd in
                    seen.insert(cwd)
                    try self.write("value.txt", UUID().uuidString, at: cwd)
                    return self.success()
                })
            ]
        ).records
        XCTAssertEqual(Set(records.map(\.sessionID)).count, 1)
        XCTAssertTrue(records.allSatisfy { $0.harness == "fake" })
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(records.filter { $0.outcome == .committed }.count, 2)
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "3")
    }

    func testSuccessPreservesDirtyCheckoutAndProducesExactlyOneCommit() async throws {
        let head = try git(["rev-parse", "HEAD"])
        try write("value.txt", "user staged\n")
        try git(["add", "value.txt"])
        try write("value.txt", "user unstaged\n")
        try write("personal.txt", "untracked\n")
        let status = try git(["status", "--porcelain"])
        let index = try git(["diff", "--cached"])
        var progress: [String] = []
        let record = try await Runner(agent: .testAgent).run(
            at: checkout,
            harness: FakeHarness { cwd in
                let active = try XCTUnwrap(Runner(agent: .testAgent).status(at: self.checkout, dataDirectory: self.data))
                XCTAssertEqual(active.phase, "Harness")
                XCTAssertEqual(try String(contentsOf: cwd.appendingPathComponent("value.txt"), encoding: .utf8), "before\n")
                try self.write("value.txt", "after\n", at: cwd)
                return self.success()
            }, dataDirectory: data, onProgress: { progress.append($0) })
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertNotNil(record.commit)
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "2")
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try git(["status", "--porcelain"]), status)
        XCTAssertEqual(try git(["diff", "--cached"]), index)
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "user unstaged\n")
        XCTAssertEqual(try Runner(agent: .testAgent).status(at: checkout, dataDirectory: data)?.commit, record.commit)
        XCTAssertTrue(try git(["log", "-1", "--format=%s", record.branch]).hasPrefix("swag: "))
        let phases = ["Setup", "Baseline", "Harness", "Review", "Verification", "Publication", "Cleanup"]
        XCTAssertEqual(progress, phases.map { $0 == "Harness" ? "Harness [fake]…" : $0 + "…" })
        let timings = record.phaseSeconds
        XCTAssertEqual(Set(timings.keys), Set(phases))
        XCTAssertTrue(timings.values.allSatisfy { $0 >= 0 && $0.isFinite })
        XCTAssertLessThanOrEqual(timings.values.reduce(0, +), try XCTUnwrap(record.finished).timeIntervalSince(record.started))
        XCTAssertNil(record.phase)
        XCTAssertEqual(try Runner(agent: .testAgent).status(at: checkout, dataDirectory: data)?.phaseSeconds, timings)
    }

    func testCommitIdentitiesSetAuthorAndCommitterWithoutChangingGitConfig() async throws {
        let inheritedAuthor = ProcessInfo.processInfo.environment["GIT_AUTHOR_NAME"]
        for (index, identity) in ["Swift Agent <swag@localhost>", "Custom Scout <custom@example.invalid>", "git"].enumerated() {
            var config = try Configuration.load(workspace: Workspace(at: checkout), agent: .testAgent)
            if index != 0 { config.git.identity = identity }
            config.git.branch = "identity-\(index)"
            let record = try await Runner(agent: .testAgent).run(
                at: checkout, configuration: config,
                harness: FakeHarness { cwd in
                    XCTAssertEqual(ProcessInfo.processInfo.environment["GIT_AUTHOR_NAME"], inheritedAuthor)
                    try self.write("value.txt", "identity change\n", at: cwd)
                    return self.success()
                }, dataDirectory: data)
            XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
            let expected = identity == "git" ? "SwiftAgent Test <test@example.invalid>" : identity
            XCTAssertEqual(
                try git(["show", "-s", "--format=%an <%ae>|%cn <%ce>", try XCTUnwrap(record.commit)]), expected + "|" + expected
            )
            XCTAssertEqual(try git(["config", "user.name"]), "SwiftAgent Test")
            XCTAssertEqual(try git(["config", "user.email"]), "test@example.invalid")
        }
    }

    func testCommitIdentityConfigAndValidation() async throws {
        try write("swag.json", #"{"git":{"identity":"Config Scout <config@example.invalid>"}}"#)
        let loaded = try Configuration.load(workspace: Workspace(at: checkout), agent: .testAgent)
        XCTAssertEqual(loaded.git.identity, "Config Scout <config@example.invalid>")
        XCTAssertEqual(try loaded.commitEnvironment()["GIT_AUTHOR_EMAIL"], "config@example.invalid")
        for identity in [
            "", "Scout", "<email>", "Scout <>", "Scout <a b>", "Scout <a> trailing", "Scout\nOther <email>", "Scout <a\0b>",
            "Scout <<email>>",
        ] {
            var config = Configuration(agent: .testAgent)
            config.git.identity = identity
            XCTAssertThrowsError(try config.validate(), identity)
        }
        var config = Configuration(agent: .testAgent)
        config.git.identity = "git"
        XCTAssertEqual(try config.commitEnvironment(), [:])
    }

    func testBaselineAndVerificationCanBeConfiguredOrSkippedIndependently() async throws {
        let before = "test $(cat value.txt) = before"
        let after = "test $(cat value.txt) = after"
        for (index, commands) in [([], [after]), ([before], []), ([], []), ([before], [after])].enumerated() {
            var config = Configuration(agent: .testAgent)
            config.git.branch = "checks-\(index)"
            config.baseline = commands.0
            config.verification = commands.1
            let record = try await Runner(agent: .testAgent).run(
                at: checkout, configuration: config,
                harness: FakeHarness { cwd in
                    try self.write("value.txt", "after\n", at: cwd)
                    return self.success()
                }, dataDirectory: data)
            XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
            XCTAssertEqual(record.baselineChecks.map(\.command), commands.0)
            XCTAssertEqual(record.checks.map(\.command), commands.1)
            XCTAssertTrue((record.baselineChecks + record.checks).allSatisfy { $0.status == 0 })
            XCTAssertEqual(record.phaseSeconds["Baseline"] == nil, commands.0.isEmpty)
            XCTAssertEqual(record.phaseSeconds["Verification"] == nil, commands.1.isEmpty)
        }
    }

    func testExplicitEmptyVerificationOverridesSwiftDetectionAndDefaultsBaselineToEmpty() async throws {
        try write("Package.swift", "Not a Swift manifest; explicit [] must prevent swift test\n")
        try write("swag.json", #"{"verification":[]}"#)
        try git(["add", "."])
        try git(["commit", "-m", "Configure skipped tests"])
        let record = try await run { cwd in
            try self.write("value.txt", "after\n", at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertTrue(record.baselineChecks.isEmpty)
        XCTAssertTrue(record.checks.isEmpty)
    }

    func testSkippingCommandsKeepsProtectedPathGuards() async throws {
        try write("swag.json", #"{"baseline":[],"verification":[],"workspace":{"protectedPaths":[".env"]}}"#)
        try git(["commit", "-am", "Skip commands"])
        let record = try await run { cwd in
            try self.write(".env", "fixture-not-a-secret", at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .rejected)

        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "2")
        XCTAssertEqual(try git(["branch", "--list", "swag/project"]), "")
    }

    func testHarnessFailureDoesNotCommitAndCleansWorktree() async throws {
        let record = try await run { cwd in
            try self.write("value.txt", "after\n", at: cwd)
            return CommandResult(status: 1, output: "failure", timedOut: false)
        }
        XCTAssertEqual(record.outcome, .harnessFailed)
        XCTAssertNotNil(record.phaseSeconds["Harness"])
        XCTAssertNotNil(record.phaseSeconds["Cleanup"])
        XCTAssertNil(record.phaseSeconds["Verification"])
        XCTAssertNil(record.phase)
        try assertNoCommit()
    }
    func testVerificationFailureDoesNotCommit() async throws {
        let record = try await run { cwd in
            try self.write("value.txt", "", at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .verificationFailed)
        XCTAssertEqual(record.baselineChecks.first?.status, 0)
        XCTAssertNotEqual(record.checks.first?.status, 0)
        try assertNoCommit()
    }
    func testPreexistingFailureCanBeFixed() async throws {
        try write("value.txt", "")
        try git(["commit", "-am", "Introduce failure"])
        let record = try await run { cwd in
            try self.write("value.txt", "fixed\n", at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertNotEqual(record.baselineChecks.first?.status, 0)
        XCTAssertEqual(record.checks.first?.status, 0)
    }
    func testConfiguredProtectedGlobBlocksPublication() async throws {
        try write("swag.json", #"{"verification":["true"],"workspace":{"protectedPaths":["*.txt"]}}"#)
        let record = try await run { cwd in
            try self.write("value.txt", "changed", at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .rejected)
        XCTAssertTrue(record.detail?.contains("Configured protected path") == true)
        try assertNoCommit()
    }

    func testAgentCommitIsRejected() async throws {
        let record = try await run { cwd in
            try self.write("value.txt", "agent\n", at: cwd)
            try self.git(["commit", "-am", "Forbidden agent commit"], at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .rejected)
        try assertNoCommit()
    }
    func testTimeoutDoesNotCommit() async throws {
        let record = try await run { _ in CommandResult(status: 9, output: "", timedOut: true) }
        XCTAssertEqual(record.outcome, .timedOut)
        try assertNoCommit()
    }
    func testCancellationDoesNotCommit() async throws {
        let record = try await run { cwd in
            try self.write("value.txt", "after\n", at: cwd)
            CLISignals.requested = 1
            return self.success()
        }
        XCTAssertEqual(record.outcome, .cancelled)
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "1")
        CLISignals.requested = 0
        let store = try StateStore(repository: Workspace(at: checkout), dataDirectory: data)
        let partial = store.directory.appendingPathComponent("worktree-" + record.id).appendingPathComponent("value.txt")
        XCTAssertEqual(try String(contentsOf: partial, encoding: .utf8), "after\n")
    }
    func testMissingVerificationDefaultsToNoChecksForNonSwiftProjects() async throws {
        try FileManager.default.removeItem(at: checkout.appendingPathComponent("swag.json"))
        try git(["commit", "-am", "Remove configuration"])
        let record = try await run { cwd in
            try self.write("value.txt", "after\n", at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertTrue(record.baselineChecks.isEmpty)
        XCTAssertTrue(record.checks.isEmpty)
    }
    func testSecondRunContinuesOnSwiftAgentBranch() async throws {
        let first = try await run { cwd in
            try self.write("value.txt", "first\n", at: cwd);
            return self.success()
        }
        let second = try await run { cwd in
            XCTAssertEqual(try String(contentsOf: cwd.appendingPathComponent("value.txt"), encoding: .utf8), "first\n")
            try self.write("value.txt", "second\n", at: cwd)
            return self.success()
        }
        XCTAssertEqual(second.outcome, .committed, second.detail ?? "")
        XCTAssertEqual(second.baseline, first.commit)
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "3")
    }
    func testDivergenceRefusesToRewriteBranch() async throws {
        let first = try await run { cwd in
            try self.write("value.txt", "first\n", at: cwd);
            return self.success()
        }
        try write("other.txt", "development\n")
        try git(["add", "."])
        try git(["commit", "-m", "Development diverges"])
        await assertThrowsAsync {
            try await run { _ in
                XCTFail("Must not invoke harness")
                return self.success()
            }
        }
        XCTAssertEqual(try git(["rev-parse", first.branch]), first.commit)
    }
    func testRepositoryLockSpansDifferentStateRoots() async throws {
        let repo = try Workspace(at: checkout)
        let lock = try RepositoryLock(at: repo.commonDirectory.appendingPathComponent("swag.lock"))
        defer { lock.release() }
        await assertThrowsAsync { try await run { _ in self.success() } }
    }
    func testInterruptedRecordIsReconciledBeforeRestart() async throws {
        let repo = try Workspace(at: checkout)
        let store = try StateStore(repository: repo, dataDirectory: data)
        try store.save(
            Record(
                id: "interrupted-test", sessionID: "interrupted-session", harness: "fixture", repository: checkout.path,
                branch: "swag/project", started: Date(), outcome: .running))
        let record = try await run { _ in self.success() }
        XCTAssertEqual(record.outcome, .noCandidate)
        let recovered = try JSONDecoder().decode(
            Record.self, from: Data(contentsOf: store.directory.appendingPathComponent("interrupted-test.json")))
        XCTAssertEqual(recovered.outcome, .interrupted)
    }
    func testBaselineMutationIsRejected() async throws {
        var configuration = Configuration(agent: .testAgent)
        configuration.verification = ["printf generated >> value.txt"]
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: configuration, harness: FakeHarness { _ in self.success() }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .rejected)
        try assertNoCommit()
    }

    func testExistingUnownedBranchIsNeverAdopted() async throws {
        try git(["branch", "swag/project"])
        await assertThrowsAsync {
            try await run { _ in
                XCTFail("Must not invoke harness")
                return self.success()
            }
        }
        XCTAssertEqual(try git(["rev-parse", "swag/project"]), try git(["rev-parse", "HEAD"]))
    }
    func testForceAdoptsDivergedBranchAndPreservesItsHistory() async throws {
        try git(["checkout", "-b", "existing"])
        try write("value.txt", "existing work\n")
        try git(["commit", "-am", "Existing branch work"])
        let tip = try git(["rev-parse", "HEAD"])
        try git(["checkout", "main"])
        try write("main.txt", "development work\n")
        try git(["add", "."])
        try git(["commit", "-m", "Diverge from target"])
        let head = try git(["rev-parse", "HEAD"])
        var config = try Configuration.load(workspace: Workspace(at: checkout), agent: .testAgent)
        config.git.branch = "existing"
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                XCTAssertEqual(
                    try String(contentsOf: cwd.appendingPathComponent("value.txt"), encoding: .utf8), "existing work\n")
                try self.write("value.txt", "improved\n", at: cwd)
                return self.success()
            }, dataDirectory: data, force: true)
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertEqual(record.baseline, tip)
        XCTAssertEqual(try git(["rev-parse", "existing^"]), tip)
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try git(["status", "--porcelain"]), "")
    }

    func testForceAdoptsExternallyChangedBranchWithoutChanges() async throws {
        let first = try await run { cwd in
            try self.write("value.txt", "first\n", at: cwd);
            return self.success()
        }
        try git(["update-ref", "refs/heads/" + first.branch, "HEAD"])
        await assertThrowsAsync {
            try await run { _ in
                XCTFail("Must require explicit adoption")
                return self.success()
            }
        }
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, harness: FakeHarness { _ in self.success() }, dataDirectory: data, force: true)
        XCTAssertEqual(record.outcome, .noCandidate)
        let followUpOutcome = try await run { _ in self.success() }.outcome
        XCTAssertEqual(followUpOutcome, .noCandidate)
    }

    func testExplicitBranchAllowsCheckedOutTargetsIncludingLinkedWorktrees() async throws {
        var config = Configuration(agent: .testAgent)
        config.verification = ["test -s value.txt"]
        config.git.branch = "main"
        let harness = FakeHarness { cwd in
            try self.write("value.txt", "after\n", at: cwd)
            return self.success()
        }
        let first = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config, harness: harness, dataDirectory: data)
        XCTAssertEqual(first.outcome, .committed, first.detail ?? "")
        XCTAssertEqual(try git(["status", "--porcelain"]), "")
        let linked = temporary.appendingPathComponent("linked-force")
        try git(["worktree", "add", "-b", "existing", linked.path])
        config.git.branch = "existing"
        let second = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "linked\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(second.outcome, .committed, second.detail ?? "")
        XCTAssertEqual(try git(["status", "--porcelain"], at: linked), "")
        XCTAssertEqual(try git(["show", "HEAD:value.txt"], at: linked), "linked")
        XCTAssertEqual(try git(["show", "HEAD:value.txt"]), "after")
    }

    func testForceDoesNotOverwriteConcurrentBranchChanges() async throws {
        try git(["branch", "existing"])
        let original = try git(["rev-parse", "HEAD"])
        var config = try Configuration.load(workspace: Workspace(at: checkout), agent: .testAgent)
        config.git.branch = "existing"
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "improvement\n", at: cwd)
                // Simulate another process deleting the target while the harness runs.
                try self.git(["update-ref", "-d", "refs/heads/existing"])
                return self.success()
            }, dataDirectory: data, force: true)
        XCTAssertNotEqual(record.outcome, .committed)
        XCTAssertEqual(try git(["branch", "--list", "existing"]), "")
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), original)
    }

    func testLinkedWorktreeUsesSameRepositoryIdentityAndLock() async throws {
        let linked = temporary.appendingPathComponent("linked")
        try git(["worktree", "add", "--detach", linked.path])
        defer { _ = try? git(["worktree", "remove", "--force", linked.path]) }
        let main = try Workspace(at: checkout)
        let other = try Workspace(at: linked)
        XCTAssertEqual(main.commonDirectory, other.commonDirectory)
        let lock = try RepositoryLock(at: main.commonDirectory.appendingPathComponent("swag.lock"))
        defer { lock.release() }
        await assertThrowsAsync {
            try await Runner(agent: .testAgent).run(
                at: linked, harness: FakeHarness { _ in self.success() }, dataDirectory: data)
        }
    }
    func testDetachedDevelopmentCheckoutIsSupported() async throws {
        try git(["checkout", "--detach"])
        let record = try await run { cwd in
            try self.write("value.txt", "after\n", at: cwd);
            return self.success()
        }
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertEqual(try git(["rev-parse", "--abbrev-ref", "HEAD"]), "HEAD")
    }

    func testEmptyRepositoryIsRejected() async throws {
        let empty = temporary.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try git(["init"], at: empty)
        XCTAssertThrowsError(try Workspace(at: empty))
    }

    func testNewSymlinkIsRejected() async throws {
        let record = try await run { cwd in
            try FileManager.default.createSymbolicLink(
                atPath: cwd.appendingPathComponent("link").path, withDestinationPath: "/etc/passwd")
            return self.success()
        }
        XCTAssertEqual(record.outcome, .rejected)
        try assertNoCommit()
    }
    func testFinalVerificationMutationIsRejected() async throws {
        // The baseline is read-only; the changed content triggers a side effect in the final check.
        var config = Configuration(agent: .testAgent)
        config.verification = ["if grep -q after value.txt; then printf mutated >> value.txt; fi"]
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "after\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .rejected)
        try assertNoCommit()
    }

    func testProtectedRenameIsRejected() async throws {
        try write("swag.json", #"{"workspace":{"protectedPaths":[".env"]}}"#)
        try write(".env", "fixture-not-a-secret")
        try git(["add", ".env"])
        try git(["commit", "-m", "Add protected fixture"])
        let record = try await run { cwd in
            try self.git(["mv", ".env", "renamed.txt"], at: cwd)
            return self.success()
        }
        XCTAssertEqual(record.outcome, .rejected)
    }

    func testHarnessLaunchErrorIsRecordedAsHarnessFailure() async throws {
        let record = try await run { _ in throw AgentError.message("fake harness disappeared") }
        XCTAssertEqual(record.outcome, .harnessFailed)
        XCTAssertTrue(record.detail?.contains("disappeared") == true)
        try assertNoCommit()
    }
    func testCorruptHistoryBlocksUnsafeRestart() async throws {
        let store = try StateStore(repository: Workspace(at: checkout), dataDirectory: data)
        try Data("invalid JSON".utf8).write(to: store.directory.appendingPathComponent("latest.json"))
        await assertThrowsAsync {
            try await run { _ in
                XCTFail("Must not resume with corrupt history")
                return self.success()
            }
        }
    }

    func testFinalVerificationCannotRelyOnIgnoredHarnessArtifacts() async throws {
        try write(".gitignore", "local-input.txt\n")
        try git(["add", ".gitignore"])
        try git(["commit", "-m", "Ignore local input"])
        let baseline = try git(["rev-parse", "HEAD"])

        var config = Configuration(agent: .testAgent)
        config.verification = ["test $(cat value.txt) = before || test -f local-input.txt"]
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "after\n", at: cwd)
                try self.write("local-input.txt", "local input\n", at: cwd)
                return self.success()
            }, dataDirectory: data)

        XCTAssertEqual(record.outcome, .verificationFailed, record.detail ?? "")
        XCTAssertEqual(try git(["rev-list", "--all", "-1"]), baseline)
        XCTAssertTrue(try git(["branch", "--list", record.branch]).isEmpty)
        XCTAssertEqual(try git(["worktree", "list", "--porcelain"]).components(separatedBy: "worktree ").count, 2)
    }

    func testTrackedBuildChangesRespectConfiguredProtection() async throws {
        // A developer's global .build ignore must not decide the expected policy.
        try git(["config", "core.excludesFile", "/dev/null"])
        try FileManager.default.createDirectory(
            at: checkout.appendingPathComponent(".build"), withIntermediateDirectories: true)
        try write(".build/tracked.txt", "original\n")
        try git(["add", "-f", ".build/tracked.txt"])
        try git(["commit", "-m", "Track a build fixture"])
        for protected in [true, false] {
            var config = try Configuration.load(workspace: Workspace(at: checkout), agent: .testAgent)
            config.workspace.protectedPaths = protected ? [".build/*"] : []
            let record = try await Runner(agent: .testAgent).run(
                at: checkout, configuration: config,
                harness: FakeHarness { cwd in
                    try self.write(".build/tracked.txt", "changed\n", at: cwd)
                    try self.write("value.txt", "after\n", at: cwd)
                    return self.success()
                }, dataDirectory: data)
            XCTAssertEqual(record.outcome, protected ? .rejected : .committed, record.detail ?? "")
            if protected {
                XCTAssertTrue(record.detail?.contains("Configured protected path: .build/tracked.txt") == true)
                XCTAssertTrue(try git(["branch", "--list", record.branch]).isEmpty)
            } else {
                XCTAssertEqual(try git(["show", "\(record.branch):.build/tracked.txt"]), "changed")
            }
        }
    }

    func testRefusesDataDirectoryInsideCheckoutBeforeWritingState() async throws {
        let inside = checkout.appendingPathComponent("state")
        let alias = temporary.appendingPathComponent("checkout-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: checkout)
        for location in [inside, alias.appendingPathComponent("state")] {
            await assertThrowsAsync {
                try await Runner(agent: .testAgent).run(
                    at: checkout,
                    harness: FakeHarness { _ in
                        XCTFail("Harness should not run")
                        return self.success()
                    }, dataDirectory: location)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: inside.path))
        XCTAssertTrue(try git(["status", "--porcelain"]).isEmpty)
    }

    func testExpandedSecretAndVerificationRemovalAndConfigurablePatchLimit() async throws {
        var config = Configuration(agent: .testAgent)
        config.verification = []
        try git(["config", "core.excludesFile", "/dev/null"])
        let secretRecord = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("token.txt", "sk-ant-api03-fixture\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(secretRecord.outcome, .rejected)

        try write("Suite.swift", "@Test func passes() {}\n")
        try git(["add", "Suite.swift"])
        try git(["commit", "-m", "Add Swift Testing fixture"])
        let removedTest = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("Suite.swift", "// removed\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(removedTest.outcome, .rejected)
        XCTAssertTrue(removedTest.detail?.contains("Removal of verification") == true)

        config.limits.maxPatchBytes = 200_000
        let largeContent = String(repeating: "a", count: 120_000) + "\n"
        let largeCommit = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("large.txt", largeContent, at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(largeCommit.outcome, .committed, largeCommit.detail ?? "")
    }

    func testSecretScanAllowsSecretRemovalBlocksDotEnvAndVerificationGuardAllowsRefactors() async throws {
        var config = Configuration(agent: .testAgent)
        config.verification = []
        try git(["config", "core.excludesFile", "/dev/null"])

        // Commit a secret and a test file so we can verify deleting the secret and refactoring the test.
        try write("leaked.txt", "sk-proj-old-secret-token\n")
        try write("Suite.swift", "@Test func oldName() { #expect(true) }\n")
        try git(["add", "leaked.txt", "Suite.swift"])
        try git(["commit", "-m", "Seed secret and test fixtures"])

        let cleanupRecord = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("leaked.txt", "redacted\n", at: cwd)
                try self.write("Suite.swift", "@Test func renamed() {\n    #expect(true)\n    #expect(1 == 1)\n}\n", at: cwd)
                try self.write(".env.example", "API_KEY=\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(cleanupRecord.outcome, .committed, cleanupRecord.detail ?? "")

        let envBlocked = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write(".env.local", "TOKEN=plain\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(envBlocked.outcome, .rejected)
        XCTAssertTrue(envBlocked.detail?.contains("Environment secret file") == true)

        let relaxed = {
            var updated = config
            updated.limits.strictVerificationGuard = false
            return updated
        }()
        let relaxedRemoval = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: relaxed,
            harness: FakeHarness { cwd in
                try self.write("Suite.swift", "// intentionally retired\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(relaxedRemoval.outcome, .committed, relaxedRemoval.detail ?? "")
    }

    func testLargePatchAboveOneMiBRespectsConfiguredMaxPatchBytes() async throws {
        var config = Configuration(agent: .testAgent)
        config.verification = []
        config.limits.maxPatchBytes = 2_000_000
        let largeContent = String(repeating: "0123456789abcdef\n", count: 75_000)  // ~1.27 MiB (> 1 MiB CommandRunner cap)
        let allowed = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("large.txt", largeContent, at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(allowed.outcome, .committed, allowed.detail ?? "")

        var tighter = config
        tighter.limits.maxPatchBytes = 500_000
        let rejected = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: tighter,
            harness: FakeHarness { cwd in
                try self.write("large2.txt", largeContent, at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(rejected.outcome, .rejected)
        XCTAssertTrue(rejected.detail?.contains("Diff exceeds safety limits") == true)
    }

    func testPatchWideVerificationGuardAllowsCrossFileTestMovesAndSecretAllowlistWorks() async throws {
        var config = Configuration(agent: .testAgent)
        config.verification = []
        try write("OldTests.swift", "func testOld() { XCTAssertEqual(1, 1) }\n")
        try git(["add", "OldTests.swift"])
        try git(["commit", "-m", "Add OldTests"])

        // Moving a test from OldTests.swift to NewTests.swift has zero net assertion removal across the patch.
        let moved = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try FileManager.default.removeItem(at: cwd.appendingPathComponent("OldTests.swift"))
                try self.write("NewTests.swift", "func testMoved() { XCTAssertEqual(1, 1) }\n", at: cwd)
                // Prose mentioning short prefixes without token payload does not false-positive.
                try self.write("Docs.md", "Never commit AKIA or AIza keys.\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(moved.outcome, .committed, moved.detail ?? "")

        // Structured secret token is blocked unless matched by secretAllowlist.
        let awsKey = "AKIA" + "0123456789ABCDEF"
        let blocked = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try FileManager.default.createDirectory(
                    at: cwd.appendingPathComponent("Fixtures"), withIntermediateDirectories: true)
                try self.write("Fixtures/sample.txt", "key=\(awsKey)\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(blocked.outcome, .rejected)

        var allowlisted = config
        allowlisted.workspace.secretAllowlist = ["Fixtures/*"]
        let allowed = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: allowlisted,
            harness: FakeHarness { cwd in
                try FileManager.default.createDirectory(
                    at: cwd.appendingPathComponent("Fixtures"), withIntermediateDirectories: true)
                try self.write("Fixtures/sample.txt", "key=\(awsKey)\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(allowed.outcome, .committed, allowed.detail ?? "")
    }

    func testVerificationGuardIgnoresProseCommentsAndIOScansTextSecrets() async throws {
        var config = Configuration(agent: .testAgent)
        config.verification = []
        try write("README.md", "We assert that every test(case) passes.\n")
        try write("Logic.swift", "// We assert invariants here.\nfunc contest(_ x: Int) -> Int { x }\n")
        try git(["add", "README.md", "Logic.swift"])
        try git(["commit", "-m", "Add prose and comment fixtures"])

        // Editing prose, comments, and unrelated identifiers like `contest(` must not trigger verification guard.
        let proseEdit = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("README.md", "Updated documentation.\n", at: cwd)
                try self.write("Logic.swift", "// Updated comment.\nfunc compute(_ x: Int) -> Int { x }\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(proseEdit.outcome, .committed, proseEdit.detail ?? "")

        // IO mode still allows binary output while blocking secrets and .env files in text output.
        var ioConfig = Configuration(agent: .testAgent)
        ioConfig.verification = []
        ioConfig.workspace.mode = .io
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent("input"), withIntermediateDirectories: true)
        try write("input/source.txt", "data\n")
        let ioSecret = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: ioConfig,
            harness: FakeHarness { cwd in
                try self.write("output/report.md", "token=ghp_1234567890abcdef123456\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(ioSecret.outcome, .rejected)
        XCTAssertTrue(ioSecret.detail?.contains("possible secrets") == true, ioSecret.detail ?? "")

        let ioEnv = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: ioConfig,
            harness: FakeHarness { cwd in
                try self.write("output/.env.prod", "SECRET=1\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(ioEnv.outcome, .rejected)
        XCTAssertTrue(ioEnv.detail?.contains("Environment secret file") == true, ioEnv.detail ?? "")

        let ioBinary = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: ioConfig,
            harness: FakeHarness { cwd in
                try Data([0x00, 0x01, 0x02, 0xFF]).write(to: cwd.appendingPathComponent("output/artifact.bin"))
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(ioBinary.outcome, .committed, ioBinary.detail ?? "")
    }

    func testTokenBudgetStopsSessionOnceCumulativeUsageReachesMaxTokens() async throws {
        var config = Configuration(agent: .testAgent)
        config.verification = []
        config.limits.maxIterations = 5
        config.limits.maxTokens = 1000
        let count = Box(0)
        struct UsageHarness: HarnessAdapter {
            let name = "usage-fixture"
            let counter: Box<Int>
            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult {
                counter.value += 1
                try Data("iter-\(counter.value)\n".utf8).write(to: cwd.appendingPathComponent("value.txt"))
                return CommandResult(
                    status: 0, output: "Update iteration \(counter.value)", timedOut: false,
                    usage: TokenUsage(inputTokens: 450, outputTokens: 100, turns: 1))
            }
        }
        let result = try await Runner(agent: .testAgent).execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: [UsageHarness(counter: count)])
        XCTAssertEqual(result.stopReason, .tokenBudget)
        XCTAssertEqual(result.records.count, 2)
    }
}

private final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
