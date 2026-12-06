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
}
