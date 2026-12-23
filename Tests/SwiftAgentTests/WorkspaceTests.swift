import Synchronization
import XCTest
@testable import SwiftAgentKit

final class WorkspaceTests: RepositoryTestCase {
    func configuration(_ delivery: Delivery = .local, io: Bool = false) -> Configuration {
        var config = Configuration(agent: .testAgent)
        config.workspace.delivery = delivery
        config.workspace.mode = io ? .io : .standard
        config.verification = []
        return config
    }
    func ordinary() throws { try FileManager.default.removeItem(at: checkout.appendingPathComponent(".git")) }

    func testResolvingPathTreatsBaseAsDirectoryWithoutTrailingSlash() {
        // A file-style base (no trailing slash) is what swift-corelibs-foundation yields after resolvingSymlinksInPath().
        let base = URL(fileURLWithPath: "/tmp/swag-root/workspace", isDirectory: false)
        XCTAssertEqual(base.resolvingPath("flows/nightly.json").path, "/tmp/swag-root/workspace/flows/nightly.json")
        XCTAssertEqual(base.resolvingPath("./env").path, "/tmp/swag-root/workspace/env")
        XCTAssertEqual(base.resolvingPath("../shared/env").path, "/tmp/swag-root/shared/env")
        XCTAssertEqual(base.resolvingPath("/etc/swag.env").path, "/etc/swag.env")
    }

    func testIODirectoryVariantsAcrossBackends() async throws {
        for backend in ["git", "git-local", "ordinary"] {
            if backend == "ordinary" { try ordinary() }
            try FileManager.default.createDirectory(
                at: checkout.appendingPathComponent(".InPuT"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: checkout.appendingPathComponent(".OUTPUT"), withIntermediateDirectories: true)
            try write(".InPuT/source.txt", "Source")
            var config = configuration(backend == "git" ? .git : .local, io: true)
            config.git.branch = backend == "ordinary" ? nil : "main"
            config.verification = ["test -s .OUTPUT/result.txt"]
            let record = try await Runner(agent: .testAgent).run(
                at: checkout, configuration: config,
                harness: FakeHarness { cwd in
                    XCTAssertEqual(
                        try String(contentsOf: cwd.appendingPathComponent("input/source.txt"), encoding: .utf8), "Source")
                    try self.write("output/result.txt", "Result", at: cwd)
                    return self.success()
                }, dataDirectory: data)
            XCTAssertTrue(record.succeeded, record.detail ?? record.outcome.rawValue)
            XCTAssertTrue(record.paths.contains(".OUTPUT/result.txt"))
            XCTAssertEqual(
                try String(contentsOf: checkout.appendingPathComponent(".OUTPUT/result.txt"), encoding: .utf8), "Result")
            for name in [".InPuT", ".OUTPUT"] { try FileManager.default.removeItem(at: checkout.appendingPathComponent(name)) }
        }
    }

    func testConventionalDirectoryRejectsAmbiguityFilesAndSymlinks() async throws {
        for name in ["input", ".INPUT"] {
            try FileManager.default.createDirectory(
                at: checkout.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        XCTAssertThrowsError(try WorkspaceFiles.conventionalDirectory("input", in: checkout))
        for name in ["input", ".INPUT"] { try FileManager.default.removeItem(at: checkout.appendingPathComponent(name)) }
        try write(".Input", "Not a directory")
        XCTAssertThrowsError(try WorkspaceFiles.conventionalDirectory("input", in: checkout))
        try FileManager.default.removeItem(at: checkout.appendingPathComponent(".Input"))
        try FileManager.default.createSymbolicLink(at: checkout.appendingPathComponent(".Input"), withDestinationURL: temporary)
        XCTAssertThrowsError(try WorkspaceFiles.conventionalDirectory("input", in: checkout))
    }

    func testOrdinaryLocalAndHistory() async throws {
        try ordinary()
        var config = configuration()
        config.limits.maxIterations = 2
        let records = try await Runner(agent: .testAgent).execute(
            RunRequest(directory: checkout, configuration: config, dataDirectory: data),
            harnesses: [
                FakeHarness { cwd in
                    XCTAssertEqual(cwd.path, self.checkout.path)
                    try self.write("value.txt", "changed", at: cwd)
                    return self.success()
                }
            ]
        ).records
        XCTAssertEqual(records.map(\.outcome), [.changed, .noCandidate])
        XCTAssertEqual(try Runner(agent: .testAgent).history(at: checkout, dataDirectory: data).count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.appendingPathComponent(".git").path))
        await assertThrowsAsync {
            try await Runner(agent: .testAgent).run(
                at: checkout, configuration: configuration(.git),
                harness: FakeHarness { _ in
                    XCTFail()
                    return self.success()
                }, dataDirectory: data)
        }
    }

    func testOrdinaryFailureLeavesChanges() async throws {
        try ordinary()
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: configuration(),
            harness: FakeHarness { cwd in
                try self.write("value.txt", "partial", at: cwd)
                return CommandResult(status: 1, output: "failed", timedOut: false)
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .harnessFailed)
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("value.txt"), encoding: .utf8), "partial")
    }

    func testIOCombinationsAndRefinement() async throws {
        for git in [true, false] {
            if !git { try ordinary() }
            for delivery in git ? [Delivery.local, .git] : [.local] {
                let fm = FileManager.default
                try? fm.removeItem(at: checkout.appendingPathComponent("output"))
                try fm.createDirectory(at: checkout.appendingPathComponent("input/nested"), withIntermediateDirectories: true)
                let material = Data([0, 255, 1, 2])
                try material.write(to: checkout.appendingPathComponent("input/nested/source.bin"))
                if git {
                    try self.git(["add", "."]);
                    try self.git(["commit", "--allow-empty", "-m", "Material"])
                }
                var config = configuration(delivery, io: true)
                config.git.branch = git ? "main" : nil
                config.limits.maxIterations = 2
                var count = 0
                let records = try await Runner(agent: .testAgent).execute(
                    RunRequest(directory: checkout, configuration: config, dataDirectory: data),
                    harnesses: [
                        FakeHarness { cwd in
                            XCTAssertEqual(
                                try Data(contentsOf: cwd.appendingPathComponent("input/nested/source.bin")), material)
                            let output = cwd.appendingPathComponent("output/result.bin")
                            var bytes = (try? Data(contentsOf: output)) ?? Data()
                            XCTAssertEqual(bytes.count, count)
                            bytes.append(255)
                            try bytes.write(to: output)
                            try self.write("scratch.txt", "discard", at: cwd)
                            count += 1
                            return self.success()
                        }
                    ]
                ).records
                XCTAssertEqual(records.count, 2)
                XCTAssertTrue(records.allSatisfy(\.succeeded), records.compactMap(\.detail).joined())
                XCTAssertTrue(
                    records.allSatisfy { $0.paths == ["output/result.bin"] }, "\(git) \(delivery): \(records.map(\.paths))")
                XCTAssertEqual(try Data(contentsOf: checkout.appendingPathComponent("output/result.bin")), Data([255, 255]))
                XCTAssertEqual(try Data(contentsOf: checkout.appendingPathComponent("input/nested/source.bin")), material)
                XCTAssertFalse(fm.fileExists(atPath: checkout.appendingPathComponent("scratch.txt").path))
            }
        }
    }

    func testIOFailurePreservesAcceptedOutputAndInput() async throws {
        try ordinary()
        let fm = FileManager.default
        try fm.createDirectory(at: checkout.appendingPathComponent("output"), withIntermediateDirectories: true)
        try write("output/accepted.txt", "accepted")
        var config = configuration(io: true)
        config.verification = ["false"]
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("output/accepted.txt", "proposal", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .verificationFailed)
        XCTAssertEqual(
            try String(contentsOf: checkout.appendingPathComponent("output/accepted.txt"), encoding: .utf8), "accepted")
        config.verification = []
        let rejected = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("input/new.txt", "tampered", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(rejected.outcome, .rejected)
        XCTAssertFalse(fm.fileExists(atPath: checkout.appendingPathComponent("input").path))
    }

    func testIOPathValidation() async throws {
        for path in ["../escape", "/tmp/output", ".git/artifacts", "input/child", "input", "."] {
            var config = configuration(io: true)
            config.io.outputDir = path
            XCTAssertThrowsError(try config.validate(), path)
        }
    }
    func testIOPushAndPRPublishOutputOnly() async throws {
        let remote = temporary.appendingPathComponent("remote.git")
        try git(["init", "--bare", remote.path])
        try git(["remote", "add", "origin", remote.path])
        for action in [GitAction.push, .pr] {
            var config = configuration(.git, io: true)
            config.git.action = action
            config.git.branch = "artifacts-" + action.rawValue
            let runner = Runner(agent: .testAgent)
            runner.pullRequests.command = { args, _, _ in
                CommandResult(
                    status: 0, output: args.prefix(2) == ["pr", "list"] ? "[]" : "https://github.com/fixture/repo/pull/1",
                    timedOut: false)
            }
            let record = try await runner.run(
                at: checkout, configuration: config,
                harness: FakeHarness { cwd in
                    try self.write("output/result.bin", "artifact", at: cwd)
                    try self.write("intermediate.txt", "discard", at: cwd)
                    return self.success()
                }, dataDirectory: data)
            XCTAssertEqual(record.outcome, action == .push ? .pushed : .prOpened, record.detail ?? "")
            XCTAssertEqual(record.delivery, .git)
            XCTAssertEqual(record.gitAction, action)
            XCTAssertEqual(record.mode, .io)
            XCTAssertEqual(record.paths, ["output/result.bin"])
            XCTAssertEqual(try git(["--git-dir=" + remote.path, "rev-parse", record.branch]), record.commit)
        }
    }

    func testIOOverridesEmptyInputAndNestedArtifacts() async throws {
        try ordinary()
        var config = configuration(io: true)
        config.io.inputDir = "materials/source"
        config.io.outputDir = "deliverables/final"
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try FileManager.default.createDirectory(
                    at: cwd.appendingPathComponent("output/nested/empty"), withIntermediateDirectories: true)
                try self.write("output/nested/report.md", "report", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .changed, record.detail ?? "")
        XCTAssertTrue(record.paths.allSatisfy { $0.hasPrefix("deliverables/final/") })
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: checkout.appendingPathComponent("deliverables/final/nested/empty").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("materials").path))
    }

    func testIOSymlinkOverridesAreRejected() async throws {
        try ordinary()
        let outside = temporary.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: checkout.appendingPathComponent("linked"), withDestinationURL: outside)
        var config = configuration(io: true)
        config.io.outputDir = "linked/output"
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { _ in
                XCTFail("Symlink path invoked harness")
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .rejected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("output").path))
    }

    func testGitIOSymlinkSeedOutputParentIsRejected() async throws {
        let outside = temporary.appendingPathComponent("outside-seed")
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("output"), withIntermediateDirectories: true)
        try write("output/secret.txt", "outside-secret", at: outside)
        try FileManager.default.createSymbolicLink(at: checkout.appendingPathComponent("linked"), withDestinationURL: outside)
        var config = configuration(.git, io: true)
        config.git.branch = "main"
        config.io.outputDir = "linked/output"
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { _ in
                XCTFail("Symlink seed output path invoked harness")
                return self.success()
            }, dataDirectory: data)
        XCTAssertFalse(record.succeeded)
        XCTAssertTrue(record.detail?.contains("symlink") == true, record.detail ?? "")
        XCTAssertEqual(try git(["rev-list", "--all", "--count"]), "1")
    }

    func testValidatePathRejectsEscapeOutsideRoot() throws {
        let escaped = checkout.appendingPathComponent("../outside/output")
        XCTAssertThrowsError(try WorkspaceFiles.validatePath(escaped, within: checkout))
        let sibling = temporary.appendingPathComponent("other/output")
        XCTAssertThrowsError(try WorkspaceFiles.validatePath(sibling, within: checkout))
        let valid = checkout.appendingPathComponent("nested/output")
        XCTAssertNoThrow(try WorkspaceFiles.validatePath(valid, within: checkout))
        let trailingSlashRoot = URL(fileURLWithPath: checkout.path + "/", isDirectory: true)
        XCTAssertNoThrow(try WorkspaceFiles.validatePath(valid, within: trailingSlashRoot))
    }

    func testGitIOConsumesUntrackedIgnoredInputWithoutDeliveringIt() async throws {
        try write(".gitignore", "input/\n")
        try git(["add", ".gitignore"])
        try git(["commit", "-m", "Ignore source material"])
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent("input"), withIntermediateDirectories: true)
        try write("input/source.txt", "material")
        var config = configuration(.git, io: true)
        config.git.branch = "main"
        config.baseline = ["test -s input/source.txt"]
        config.verification = ["test -s input/source.txt && test -s output/report.txt"]
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                XCTAssertEqual(
                    try String(contentsOf: cwd.appendingPathComponent("input/source.txt"), encoding: .utf8), "material")
                try self.write("output/report.txt", "deliverable", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .committed, record.detail ?? "")
        XCTAssertEqual(record.paths, ["output/report.txt"])
        XCTAssertEqual(try git(["ls-tree", "--name-only", "HEAD", "input"]), "")
    }

    func testGitIOPreservesAndStagesIgnoredOutput() async throws {
        try write(".gitignore", "output/\n")
        try git(["add", ".gitignore"])
        try git(["commit", "-m", "Ignore generated artifacts"])
        try FileManager.default.createDirectory(
            at: checkout.appendingPathComponent("output"), withIntermediateDirectories: true)
        try write("output/report.txt", "existing")
        for delivery in [Delivery.local, .git] {
            var config = configuration(delivery, io: true)
            config.git.branch = "main"
            let record = try await Runner(agent: .testAgent).run(
                at: checkout, configuration: config,
                harness: FakeHarness { cwd in
                    let path = cwd.appendingPathComponent("output/report.txt")
                    let previous = try String(contentsOf: path, encoding: .utf8)
                    XCTAssertTrue(previous.hasPrefix("existing"))
                    try Data((previous + " refined").utf8).write(to: path)
                    return self.success()
                }, dataDirectory: data)
            XCTAssertTrue(record.succeeded, record.detail ?? "")
            XCTAssertEqual(record.paths, ["output/report.txt"])
        }
        XCTAssertTrue(try git(["show", "HEAD:output/report.txt"]).hasPrefix("existing"))
    }

    func testOrdinaryInventorySkipsPackageCaches() async throws {
        try ordinary()
        for dir in [".swiftpm", "node_modules/pkg", "DerivedData/Build", "vendor/lib"] {
            try FileManager.default.createDirectory(at: checkout.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try write(".swiftpm/manifest.db", "cache")
        try write("node_modules/pkg/index.js", "module.exports = 1;")
        try write("DerivedData/Build/app.o", "obj")
        try write("vendor/lib/dep.swift", "dep")
        let excluded = try WorkspaceFiles.inventory(checkout, excludingMetadata: true, extraExclusions: ["vendor/*"])
        XCTAssertNil(excluded[".swiftpm/manifest.db"])
        XCTAssertNil(excluded["node_modules/pkg/index.js"])
        XCTAssertNil(excluded["DerivedData/Build/app.o"])
        XCTAssertNil(excluded["vendor/lib/dep.swift"])
        XCTAssertNotNil(excluded["value.txt"])

        let included = try WorkspaceFiles.inventory(checkout, excludingMetadata: false)
        XCTAssertNotNil(included["node_modules/pkg/index.js"])
    }

    func testOrdinaryDirectoryReconcilesInterruptedRecordBeforeRun() async throws {
        try ordinary()
        let store = try StateStore(repository: Workspace(at: checkout), dataDirectory: data)
        try store.save(
            Record(
                id: "ordinary-interrupted", sessionID: "sess-interrupted", harness: "fixture", repository: checkout.path,
                branch: "workspace", started: Date(), outcome: .running))
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: configuration(), harness: FakeHarness { _ in self.success() }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .noCandidate)
        let recovered = try JSONDecoder().decode(
            Record.self, from: Data(contentsOf: store.directory.appendingPathComponent("ordinary-interrupted.json")))
        XCTAssertEqual(recovered.outcome, .interrupted)
        XCTAssertTrue(recovered.detail?.contains("Ordinary workspace edits may remain") == true)
    }

    func testOrdinaryDirectoryEnforcesPatchGuardsAndProvidesUnifiedDiffToReviewer() async throws {
        try ordinary()
        var config = configuration()
        config.verification = []

        // Reviewer receives an actual unified diff of the modified text file, not just path names.
        final class InspectingReviewer: HarnessAdapter {
            let name = "reviewer"
            private let capturedPrompt = Mutex("")
            var text: String { capturedPrompt.withLock { $0 } }
            func detect(in directory: URL) async throws {}
            func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult {
                capturedPrompt.withLock { $0 = prompt }
                return CommandResult(status: 0, output: #"{"accepted":true,"reason":"Diff looks clean"}"#, timedOut: false)
            }
        }
        let reviewer = InspectingReviewer()
        let ok = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "after\n", at: cwd)
                return self.success()
            }, dataDirectory: data, reviewer: reviewer)
        XCTAssertEqual(ok.outcome, .changed, ok.detail ?? "")
        let capturedText = reviewer.text
        XCTAssertTrue(capturedText.contains("diff --git a/value.txt b/value.txt"), capturedText)
        XCTAssertTrue(capturedText.contains("-before"), capturedText)
        XCTAssertTrue(capturedText.contains("+after"), capturedText)

        // Secret scanning also protects ordinary non-Git workspaces.
        let blocked = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("leak.txt", "token=ghp_1234567890abcdef123456\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(blocked.outcome, .rejected)

        // Binary writes in ordinary standard mode are also rejected for human review.
        let binaryBlocked = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try Data([0x00, 0x01, 0x02, 0x03]).write(to: cwd.appendingPathComponent("blob.bin"))
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(binaryBlocked.outcome, .rejected)
        XCTAssertTrue(binaryBlocked.detail?.contains("Binary changes require human review") == true)
    }

    func testOrdinaryDirectoryRejectsSymlinkChangesAndAllowsUntouchedSymlinks() async throws {
        try ordinary()
        let fm = FileManager.default
        var config = configuration()
        config.verification = []

        // A pre-existing symlink that is not modified does not block ordinary edits.
        let existingLink = checkout.appendingPathComponent("existing-link")
        try fm.createSymbolicLink(atPath: existingLink.path, withDestinationPath: "value.txt")
        let initialInventory = try WorkspaceFiles.inventory(checkout)
        XCTAssertNotNil(initialInventory["existing-link"])
        let untouched = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("value.txt", "updated\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(untouched.outcome, .changed, untouched.detail ?? "")

        // Newly created symlink (valid target) is rejected, including inside a subdirectory.
        let newLink = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try fm.createDirectory(at: cwd.appendingPathComponent("sub"), withIntermediateDirectories: true)
                try fm.createSymbolicLink(
                    atPath: cwd.appendingPathComponent("sub/new-link").path, withDestinationPath: "/etc/passwd")
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(newLink.outcome, .rejected)
        XCTAssertNotNil(try WorkspaceFiles.inventory(checkout)["sub/new-link"])
        XCTAssertTrue(
            newLink.detail?.contains("Symlink or submodule changes require human review") == true, newLink.detail ?? "")
        try fm.removeItem(at: checkout.appendingPathComponent("sub"))

        // Newly created dangling symlink (target does not exist) is also rejected.
        let danglingLink = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try fm.createSymbolicLink(
                    atPath: cwd.appendingPathComponent("dangling-link").path,
                    withDestinationPath: "/nonexistent/swiftagent-target")
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(danglingLink.outcome, .rejected)
        XCTAssertTrue(
            danglingLink.detail?.contains("Symlink or submodule changes require human review") == true,
            danglingLink.detail ?? "")
        try fm.removeItem(at: checkout.appendingPathComponent("dangling-link"))

        // Modifying an existing symlink target is rejected.
        let retargeted = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                let link = cwd.appendingPathComponent("existing-link")
                try fm.removeItem(at: link)
                try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "/etc/hosts")
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(retargeted.outcome, .rejected)
        XCTAssertTrue(
            retargeted.detail?.contains("Symlink or submodule changes require human review") == true, retargeted.detail ?? "")

        // Replacing a regular file with a symlink is rejected.
        try write("target.txt", "regular\n")
        let replacedWithLink = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                let target = cwd.appendingPathComponent("target.txt")
                try fm.removeItem(at: target)
                try fm.createSymbolicLink(atPath: target.path, withDestinationPath: "value.txt")
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(replacedWithLink.outcome, .rejected)
        XCTAssertTrue(
            replacedWithLink.detail?.contains("Symlink or submodule changes require human review") == true,
            replacedWithLink.detail ?? "")
        try fm.removeItem(at: checkout.appendingPathComponent("target.txt"))

        // Deleting a pre-existing symlink is also rejected for parity with Git mode.
        let deletedLink = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try fm.removeItem(at: cwd.appendingPathComponent("existing-link"))
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(deletedLink.outcome, .rejected)
        XCTAssertTrue(
            deletedLink.detail?.contains("Symlink or submodule changes require human review") == true, deletedLink.detail ?? "")

        #if os(macOS)
            var protectedConfig = config
            protectedConfig.workspace.protectedPaths = ["secret.txt"]
            let caseVariant = try await Runner(agent: .testAgent).run(
                at: checkout, configuration: protectedConfig,
                harness: FakeHarness { cwd in
                    try self.write("SECRET.TXT", "blocked\n", at: cwd)
                    return self.success()
                }, dataDirectory: data)
            XCTAssertEqual(caseVariant.outcome, .rejected)
            XCTAssertTrue(caseVariant.detail?.contains("Configured protected path") == true, caseVariant.detail ?? "")
        #endif
    }

    func testInventoryStatCacheAndIsolatedReviewCopy() throws {
        let dir = temporary.appendingPathComponent("cache-test")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let aged = dir.appendingPathComponent("aged.txt")
        let fresh = dir.appendingPathComponent("fresh.txt")
        try Data("stable-content".utf8).write(to: aged)
        try Data("aaaaaa".utf8).write(to: fresh)
        // Backdate `aged.txt` beyond the 2-second racy-file window so its stat entry is cacheable.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: aged.path)

        var cache: WorkspaceFiles.InventoryCache? = WorkspaceFiles.InventoryCache()
        let first = try WorkspaceFiles.inventory(dir, cache: &cache)
        XCTAssertEqual(cache?.hits, 0)
        let second = try WorkspaceFiles.inventory(dir, cache: &cache)
        XCTAssertEqual(first, second)
        XCTAssertEqual(cache?.hits, 1, "Aged unchanged file should hit stat cache while fresh file re-hashes")

        // Same-size in-place modification on fresh file must still be detected immediately.
        try Data("bbbbbb".utf8).write(to: fresh)
        let third = try WorkspaceFiles.inventory(dir, cache: &cache)
        XCTAssertNotEqual(third["fresh.txt"], first["fresh.txt"])
        XCTAssertEqual(third["aged.txt"], first["aged.txt"])

        // Cloned review copy must be fully isolated from mutations.
        let reviewCopy = temporary.appendingPathComponent("review-copy")
        try WorkspaceFiles.copyForReview(dir, to: reviewCopy)
        try Data("mutated".utf8).write(to: reviewCopy.appendingPathComponent("aged.txt"))
        XCTAssertEqual(try String(contentsOf: aged, encoding: .utf8), "stable-content")
    }

    func testDirectUnifiedDiffEmitsHunkHeadersContextLinesAndHandlesLargePreexistingFiles() async throws {
        let oldDoc = (1...12).map { "line \($0)" }.joined(separator: "\n")
        let newDoc = (1...12).map { $0 == 6 ? "line 6 modified" : "line \($0)" }.joined(separator: "\n")
        let diff = DirectIterationBackend.unifiedDiff(path: "doc.txt", oldText: oldDoc, newText: newDoc)
        XCTAssertTrue(diff.contains("--- a/doc.txt"))
        XCTAssertTrue(diff.contains("+++ b/doc.txt"))
        XCTAssertTrue(diff.contains("@@ -3,7 +3,7 @@"), diff)
        XCTAssertTrue(diff.contains(" line 5"))
        XCTAssertTrue(diff.contains("-line 6"))
        XCTAssertTrue(diff.contains("+line 6 modified"))
        XCTAssertTrue(diff.contains(" line 7"))
        XCTAssertFalse(diff.contains(" line 1\n"))

        let added = DirectIterationBackend.unifiedDiff(path: "new.txt", oldText: nil, newText: "hello\nworld")
        XCTAssertTrue(added.contains("--- /dev/null"))
        XCTAssertTrue(added.contains("@@ -0,0 +1,2 @@"), added)

        // Modifying a pre-existing file larger than the per-file snapshot cap must not treat it as /dev/null.
        try FileManager.default.removeItem(at: checkout.appendingPathComponent(".git"))
        let big = String(repeating: "a", count: 600_000) + "\n"
        try write("large.txt", big)
        var config = Configuration(agent: .testAgent)
        config.workspace.delivery = .local
        config.verification = []
        let record = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("large.txt", big + "tail\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(record.outcome, .changed, record.detail ?? "")
    }

    func testDirectBackendScansModifiedLargeFilesForSecretsVerificationAndSize() async throws {
        try ordinary()
        var config = configuration()
        config.verification = []

        // 1. Secret appended to a pre-existing >512 KiB file (even inside an overlong single line) is rejected.
        let bigLine = String(repeating: "a", count: 600_000)
        try write("large.txt", bigLine + "\n")
        let token = "ghp_" + "1234567890abcdef123456"
        let secretRejected = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("large.txt", bigLine + " " + token + "\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(secretRejected.outcome, .rejected)
        XCTAssertTrue(
            secretRejected.detail?.contains("Possible secret detected in large.txt") == true, secretRejected.detail ?? "")
        XCTAssertFalse(secretRejected.detail?.contains(token) == true, secretRejected.detail ?? "")

        // Allowlisting the large file path permits the edit.
        var allowlisted = config
        allowlisted.workspace.secretAllowlist = ["large.txt"]
        try write("large.txt", bigLine + "\n")
        let secretAllowed = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: allowlisted,
            harness: FakeHarness { cwd in
                try self.write("large.txt", bigLine + "\ntoken=\(token)\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(secretAllowed.outcome, .changed, secretAllowed.detail ?? "")

        // 2. Appending more than maxPatchBytes to a large file or creating a >512 KiB new file triggers maxPatchBytes.
        try write("large.txt", bigLine + "\n")
        let oversizedAppend = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("large.txt", bigLine + "\n" + String(repeating: "b", count: 120_000) + "\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(oversizedAppend.outcome, .rejected)
        XCTAssertTrue(
            oversizedAppend.detail?.contains("Diff exceeds maxPatchBytes limit") == true, oversizedAppend.detail ?? "")

        try write("large.txt", bigLine + "\n")
        let oversizedNewFile = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("brand-new-huge.txt", String(repeating: "c", count: 600_000) + "\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(oversizedNewFile.outcome, .rejected)
        XCTAssertTrue(
            oversizedNewFile.detail?.contains("Diff exceeds maxPatchBytes limit") == true, oversizedNewFile.detail ?? "")
        try? FileManager.default.removeItem(at: checkout.appendingPathComponent("brand-new-huge.txt"))

        // 3. Pre-existing >512 KiB Swift test file enforces strictVerificationGuard (removal, skip, and cross-file moves).
        let padding = String(repeating: "// filler\n", count: 60_000)
        let testLine = "@" + "Test func passes() { #" + "expect(true) }\n"
        try write("LargeSuite.swift", padding + testLine)
        let removedVerification = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("LargeSuite.swift", padding + "// retired\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(removedVerification.outcome, .rejected)
        XCTAssertTrue(
            removedVerification.detail?.contains("Removal of verification requires human review") == true,
            removedVerification.detail ?? "")

        try write("LargeSuite.swift", padding + testLine)
        let skipLine = "throw XCT" + "Skip(\"disabled\")\n"
        let addedSkip = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("LargeSuite.swift", padding + testLine + skipLine, at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(addedSkip.outcome, .rejected)
        XCTAssertTrue(addedSkip.detail?.contains("added 1 skip marker(s), removed 0") == true, addedSkip.detail ?? "")

        try write("LargeSuite.swift", padding + testLine)
        let movedTest = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: config,
            harness: FakeHarness { cwd in
                try self.write("LargeSuite.swift", padding + "// moved\n", at: cwd)
                try self.write("SmallSuite.swift", testLine, at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(movedTest.outcome, .changed, movedTest.detail ?? "")

        // 4. Pre-existing file skipped due to totalSnapshotLimit is still scanned for secrets.
        try write("a-budget.txt", String(repeating: "a", count: 80))
        try write("z-overflow.txt", "clean\n")
        let repo = try Workspace(at: checkout)
        let store = try StateStore(repository: repo, dataDirectory: data)
        let backend = try DirectIterationBackend(
            repo: repo, config: config, harnessName: "fixture", store: store, sessionID: "sess-cap", taskPath: nil,
            perFileSnapshotLimit: 524_288, totalSnapshotLimit: 64)
        try backend.setup()
        try write("z-overflow.txt", "clean\nkey=\(token)\n")
        await assertThrowsAsync { _ = try await backend.collectAndValidateCandidate(claimingCompletion: false) { _, _, _ in } }
    }

    func testOrdinaryIOScansModifiedPreexistingOutputFilesForSecrets() async throws {
        try ordinary()
        let fm = FileManager.default
        try fm.createDirectory(at: checkout.appendingPathComponent("input"), withIntermediateDirectories: true)
        try fm.createDirectory(at: checkout.appendingPathComponent("output"), withIntermediateDirectories: true)
        try write("input/source.txt", "seed\n")
        try write("output/report.txt", "initial report\n")

        var ioConfig = configuration(io: true)
        ioConfig.verification = []
        let token = "AKIA" + "0123456789ABCDEF"
        let rejected = try await Runner(agent: .testAgent).run(
            at: checkout, configuration: ioConfig,
            harness: FakeHarness { cwd in
                try self.write("output/report.txt", "initial report\naws=\(token)\n", at: cwd)
                return self.success()
            }, dataDirectory: data)
        XCTAssertEqual(rejected.outcome, .rejected)
        XCTAssertTrue(rejected.detail?.contains("Possible secret detected in output/report.txt") == true, rejected.detail ?? "")
        XCTAssertFalse(rejected.detail?.contains(token) == true, rejected.detail ?? "")
    }
}
