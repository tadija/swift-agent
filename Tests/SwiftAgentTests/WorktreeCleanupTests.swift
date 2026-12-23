import XCTest
@testable import SwiftAgentKit

final class WorktreeCleanupTests: RepositoryTestCase {
    func testCleanupRemovesUnregisteredRemainder() throws {
        let workspace = try Workspace(at: checkout)
        let directory = data.appendingPathComponent("worktree-remainder")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try git(["worktree", "add", "--detach", directory.path])
        let gitFile = try Data(contentsOf: directory.appendingPathComponent(".git"))
        try git(["worktree", "remove", "--force", directory.path])
        // Reproduce files remaining after Git removed its administrative entry.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try gitFile.write(to: directory.appendingPathComponent(".git"))
        try write("cache.pcm", "compiler cache", at: directory)
        try workspace.removeDisposableWorktree(at: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertEqual(try git(["status", "--porcelain"]), "")
    }

    func testCleanupRemovesRegisteredDisposableWorktree() throws {
        let directory = temporary.appendingPathComponent("disposable")
        try git(["worktree", "add", "--detach", directory.path])
        try write("untracked", "discard", at: directory)
        try Workspace(at: checkout).removeDisposableWorktree(at: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertFalse(try git(["worktree", "list", "--porcelain"]).contains(directory.path))
    }

    func testCleanupCannotRemoveMainWorkspace() throws {
        XCTAssertThrowsError(try Workspace(at: checkout).removeDisposableWorktree(at: checkout))
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("value.txt").path))
    }

    func testAsyncWorkspaceOpenAndWorktreeCleanupMatchSync() async throws {
        let syncGit = try Workspace(at: checkout)
        let asyncGit = try await Workspace.open(at: checkout)
        XCTAssertEqual(syncGit.isGit, asyncGit.isGit)
        XCTAssertEqual(syncGit.root, asyncGit.root)
        XCTAssertEqual(syncGit.commonDirectory, asyncGit.commonDirectory)
        let asyncGitBranch = try await asyncGit.currentBranchAsync()
        let asyncGitFields = try await asyncGit.worktreeFieldsAsync()
        XCTAssertEqual(try syncGit.currentBranch(), asyncGitBranch)
        XCTAssertEqual(try syncGit.worktreeFields(), asyncGitFields)

        let ordinaryDir = temporary.appendingPathComponent("ordinary")
        try FileManager.default.createDirectory(at: ordinaryDir, withIntermediateDirectories: true)
        let syncOrdinary = try Workspace(at: ordinaryDir)
        let asyncOrdinary = try await Workspace.open(at: ordinaryDir)
        XCTAssertFalse(asyncOrdinary.isGit)
        XCTAssertEqual(syncOrdinary.root.path, asyncOrdinary.root.path)
        XCTAssertEqual(syncOrdinary.commonDirectory.path, asyncOrdinary.commonDirectory.path)
        let asyncOrdinaryBranch = try await asyncOrdinary.currentBranchAsync()
        let asyncOrdinaryFields = try await asyncOrdinary.worktreeFieldsAsync()
        XCTAssertEqual(try syncOrdinary.currentBranch(), asyncOrdinaryBranch)
        XCTAssertEqual(try syncOrdinary.worktreeFields(), asyncOrdinaryFields)

        let directory = temporary.appendingPathComponent("disposable-async")
        try git(["worktree", "add", "--detach", directory.path])
        try write("untracked", "discard", at: directory)
        try await asyncGit.removeDisposableWorktreeAsync(at: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertFalse(try git(["worktree", "list", "--porcelain"]).contains(directory.path))
    }

    func testDiscoverySessionTransitionsCoverGitOrdinaryAndErrorPaths() throws {
        // Git discovery progresses deterministically through probe -> toplevel -> commonDir -> verifyHead -> finish.
        var gitSession = Workspace.DiscoverySession(directory: checkout)
        XCTAssertEqual(gitSession.initialStep.arguments, ["git", "rev-parse", "--is-inside-work-tree"])
        XCTAssertTrue(gitSession.initialStep.cancellable)

        guard
            case .next(let toplevelStep) = try gitSession.advance(
                with: CommandResult(status: 0, output: "true\n", timedOut: false))
        else { return XCTFail("Expected toplevel transition") }
        XCTAssertEqual(toplevelStep.arguments, ["git", "rev-parse", "--show-toplevel"])

        guard
            case .next(let commonDirStep) = try gitSession.advance(
                with: CommandResult(status: 0, output: checkout.path + "\n", timedOut: false))
        else { return XCTFail("Expected commonDir transition") }
        XCTAssertEqual(commonDirStep.arguments, ["git", "rev-parse", "--path-format=absolute", "--git-common-dir"])

        let gitDir = checkout.appendingPathComponent(".git")
        guard
            case .next(let verifyHeadStep) = try gitSession.advance(
                with: CommandResult(status: 0, output: gitDir.path + "\n", timedOut: false))
        else { return XCTFail("Expected verifyHead transition") }
        XCTAssertEqual(
            verifyHeadStep.arguments, ["git", "-c", "core.hooksPath=/dev/null", "rev-parse", "--verify", "HEAD^{commit}"])
        XCTAssertFalse(verifyHeadStep.cancellable)
        XCTAssertEqual(verifyHeadStep.environment["GIT_TERMINAL_PROMPT"], "0")
        XCTAssertEqual(verifyHeadStep.environment["GIT_NO_REPLACE_OBJECTS"], "1")

        guard
            case .finish(let discoveredGit) = try gitSession.advance(
                with: CommandResult(status: 0, output: "0123456789abcdef\n", timedOut: false))
        else { return XCTFail("Expected finish transition") }
        XCTAssertTrue(discoveredGit.isGit)
        XCTAssertEqual(discoveredGit.root.path, checkout.standardizedFileURL.resolvingSymlinksInPath().path)
        XCTAssertEqual(discoveredGit.commonDirectory.path, gitDir.standardizedFileURL.resolvingSymlinksInPath().path)

        // Non-Git discovery finishes immediately after probe.
        let ordinaryDir = temporary.appendingPathComponent("ordinary-session")
        try FileManager.default.createDirectory(at: ordinaryDir, withIntermediateDirectories: true)
        var ordinarySession = Workspace.DiscoverySession(directory: ordinaryDir)
        guard
            case .finish(let discoveredOrdinary) = try ordinarySession.advance(
                with: CommandResult(status: 128, output: "", timedOut: false))
        else { return XCTFail("Expected ordinary directory finish transition") }
        XCTAssertFalse(discoveredOrdinary.isGit)
        XCTAssertEqual(discoveredOrdinary.root.path, ordinaryDir.standardizedFileURL.resolvingSymlinksInPath().path)

        // Missing directory fails on probe, and truncated/failing git steps throw cleanly.
        var missingSession = Workspace.DiscoverySession(directory: temporary.appendingPathComponent("does-not-exist"))
        XCTAssertThrowsError(try missingSession.advance(with: CommandResult(status: 128, output: "", timedOut: false)))

        var truncatedSession = Workspace.DiscoverySession(directory: checkout)
        _ = try truncatedSession.advance(with: CommandResult(status: 0, output: "true\n", timedOut: false))
        XCTAssertThrowsError(
            try truncatedSession.advance(
                with: CommandResult(
                    status: 0, output: checkout.path, timedOut: false, outputTruncated: true, outputIsUTF8: true)))

        var unbornHeadSession = Workspace.DiscoverySession(directory: checkout)
        _ = try unbornHeadSession.advance(with: CommandResult(status: 0, output: "true\n", timedOut: false))
        _ = try unbornHeadSession.advance(with: CommandResult(status: 0, output: checkout.path + "\n", timedOut: false))
        _ = try unbornHeadSession.advance(with: CommandResult(status: 0, output: gitDir.path + "\n", timedOut: false))
        XCTAssertThrowsError(
            try unbornHeadSession.advance(
                with: CommandResult(status: 128, output: "fatal: Needed a single revision", timedOut: false)))
    }

    func testSyncAndAsyncWorkspaceDiscoveryShareErrorAndSubdirectoryBehavior() async throws {
        let nested = checkout.appendingPathComponent("subdir/inner")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let syncNested = try Workspace(at: nested)
        let asyncNested = try await Workspace.open(at: nested)
        XCTAssertTrue(syncNested.isGit)
        XCTAssertEqual(syncNested.root, asyncNested.root)
        XCTAssertEqual(syncNested.commonDirectory, asyncNested.commonDirectory)

        let missing = temporary.appendingPathComponent("missing-workspace")
        XCTAssertThrowsError(try Workspace(at: missing))
        await assertThrowsAsync { _ = try await Workspace.open(at: missing) }

        let unborn = temporary.appendingPathComponent("unborn-repo")
        try FileManager.default.createDirectory(at: unborn, withIntermediateDirectories: true)
        XCTAssertEqual(try CommandRunner().run("/usr/bin/env", ["git", "init", "-b", "main"], cwd: unborn).status, 0)
        XCTAssertThrowsError(try Workspace(at: unborn))
        await assertThrowsAsync { _ = try await Workspace.open(at: unborn) }
    }
}
