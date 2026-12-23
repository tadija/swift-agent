import XCTest
@testable import SwiftAgentKit

final class ScheduleTests: RepositoryTestCase {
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
        let logURL = scheduler.directory.appendingPathComponent(schedule.id + ".log")
        #if os(macOS)
            let plistData = try Data(contentsOf: scheduler.directory.appendingPathComponent(schedule.id + ".plist"))
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
            let intervals = try XCTUnwrap(plist["StartCalendarInterval"] as? [[String: Int]])
            XCTAssertEqual(intervals.map { $0["Weekday"] }, [1, 3, 5])
            XCTAssertEqual(plist["StandardOutPath"] as? String, logURL.path)
            XCTAssertEqual(plist["StandardErrorPath"] as? String, logURL.path)
        #else
            let service = try String(
                contentsOf: scheduler.directory.appendingPathComponent("swag-\(schedule.id).service"), encoding: .utf8)
            let escapedLog = logURL.path.replacingOccurrences(of: "%", with: "%%")
            XCTAssertTrue(service.contains("StandardOutput=append:\(escapedLog)\n"))
            XCTAssertTrue(service.contains("StandardError=append:\(escapedLog)\n"))
            let timer = try String(
                contentsOf: scheduler.directory.appendingPathComponent("swag-\(schedule.id).timer"), encoding: .utf8)
            XCTAssertTrue(timer.contains("OnCalendar=Mon,Wed,Fri *-*-* 04:15:00"))
        #endif

        try Data("line1\nline2\nline3\n".utf8).write(to: logURL)
        XCTAssertEqual(try scheduler.logs(schedule.id, tail: 2), "line2\nline3")
        XCTAssertEqual(try scheduler.logs(schedule.id), "line1\nline2\nline3\n")

        let statuses = try scheduler.status(id: schedule.id) { _, _ in CommandResult(status: 0, output: "ok", timedOut: false) }
        XCTAssertEqual(statuses.count, 1)
        XCTAssertEqual(statuses[0].schedule, "mon,wed,fri 04:15")
        XCTAssertEqual(statuses[0].logPath, logURL.path)
        XCTAssertTrue(statuses[0].logExists)
        XCTAssertGreaterThan(statuses[0].logBytes, 0)
        try scheduler.remove(schedule.id) { _, _ in CommandResult(status: 0, output: "", timedOut: false) }
    }

    func testSystemdUnitGenerationRedirectsStdoutAndStderrToLogFile() throws {
        let scheduler = try Scheduler(dataDirectory: data)
        let schedule = try scheduler.add(repository: checkout, executable: "/usr/local/bin/swag", at: "05:30", duration: "1h")
        let statuses = try scheduler.status(id: schedule.id) { _, _ in CommandResult(status: 0, output: "", timedOut: false) }
        let expectedLogPath = try XCTUnwrap(statuses.first?.logPath)
        let scriptPath = scheduler.directory.appendingPathComponent(schedule.id + ".sh").path

        let service = Scheduler.systemdServiceUnit(scriptPath: scriptPath, logPath: expectedLogPath)
        let escapedLog = expectedLogPath.replacingOccurrences(of: "%", with: "%%")
        XCTAssertEqual(
            service,
            "[Service]\nType=oneshot\nExecStart=/bin/sh \"\(scriptPath)\"\n"
                + "StandardOutput=append:\(escapedLog)\nStandardError=append:\(escapedLog)\n")

        let specialScript = "/tmp/my schedules/100% \"quoted\"\\run.sh"
        let specialLog = "/tmp/my schedules/100% \"quoted\"\\run.log"
        let specialService = Scheduler.systemdServiceUnit(scriptPath: specialScript, logPath: specialLog)
        XCTAssertTrue(specialService.contains("ExecStart=/bin/sh \"/tmp/my schedules/100%% \\\"quoted\\\"\\\\run.sh\"\n"))
        XCTAssertTrue(specialService.contains("StandardOutput=append:/tmp/my schedules/100%% \"quoted\"\\run.log\n"))
        XCTAssertTrue(specialService.contains("StandardError=append:/tmp/my schedules/100%% \"quoted\"\\run.log\n"))

        XCTAssertEqual(
            Scheduler.systemdTimerUnit(at: "05:30", days: nil),
            "[Timer]\nOnCalendar=*-*-* 05:30:00\nPersistent=false\n[Install]\nWantedBy=timers.target\n")
        XCTAssertEqual(
            Scheduler.systemdTimerUnit(at: "05:30", days: ["mon", "wed", "fri"]),
            "[Timer]\nOnCalendar=Mon,Wed,Fri *-*-* 05:30:00\nPersistent=false\n[Install]\nWantedBy=timers.target\n")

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

    func testScheduleRemoveAsyncUnloadsInstalledTimerAndPreservesFilesOnFailure() async throws {
        let scheduler = try Scheduler(dataDirectory: data)
        let schedule = try await scheduler.addAsync(
            repository: checkout, executable: "/usr/local/bin/swag", at: "03:45", duration: "1h")
        #if os(macOS)
            var failedCalls: [(String, [String])] = []
            await assertThrowsAsync {
                try await scheduler.removeAsync(schedule.id) { exe, args in
                    failedCalls.append((exe, args))
                    if args.first == "print" { return CommandResult(status: 0, output: "loaded", timedOut: false) }
                    return CommandResult(status: 1, output: "bootout failed", timedOut: false)
                }
            }
            XCTAssertEqual(failedCalls.map(\.1.first), ["print", "bootout"])
            XCTAssertEqual(try scheduler.list().map(\.id), [schedule.id])

            var successCalls: [(String, [String])] = []
            try await scheduler.removeAsync(schedule.id) { exe, args in
                successCalls.append((exe, args))
                return CommandResult(status: 0, output: "", timedOut: false)
            }
            XCTAssertEqual(successCalls.map(\.1.first), ["print", "bootout"])
            XCTAssertTrue(try scheduler.list().isEmpty)
        #else
            try await scheduler.removeAsync(schedule.id) { _, _ in CommandResult(status: 0, output: "", timedOut: false) }
            XCTAssertTrue(try scheduler.list().isEmpty)
        #endif
    }

    func testScheduleAddCreatesPrivateFiles() throws {
        let scheduler = try Scheduler(dataDirectory: data)
        let schedule = try scheduler.add(repository: checkout, executable: "/usr/local/bin/swag", at: "06:00", duration: "1h")
        defer { try? scheduler.remove(schedule.id) { _, _ in CommandResult(status: 0, output: "", timedOut: false) } }

        let jsonAttrs = try FileManager.default.attributesOfItem(
            atPath: scheduler.directory.appendingPathComponent(schedule.id + ".json").path)
        XCTAssertEqual((jsonAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let scriptAttrs = try FileManager.default.attributesOfItem(
            atPath: scheduler.directory.appendingPathComponent(schedule.id + ".sh").path)
        XCTAssertEqual((scriptAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        #if os(macOS)
            let plistAttrs = try FileManager.default.attributesOfItem(
                atPath: scheduler.directory.appendingPathComponent(schedule.id + ".plist").path)
            XCTAssertEqual((plistAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        #else
            for ext in ["service", "timer"] {
                let unitAttrs = try FileManager.default.attributesOfItem(
                    atPath: scheduler.directory.appendingPathComponent("swag-\(schedule.id).\(ext)").path)
                XCTAssertEqual((unitAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600, ext)
            }
        #endif
    }
}
