import Foundation
import GitTestKit
import Testing

@testable import GitCore

@Suite struct WorktreeTests {
    func token(_ action: DestructiveAction) -> ConfirmationToken {
        ConfirmationRequest(action: action, title: "", context: "", changes: "", recoverability: "", verb: "OK")
            .confirm()
    }

    @Test func listsMainNewBranchExistingAndDetachedWithUnusualPaths() async throws {
        let (sandbox, repo, handle) = try await Ops.single()
        let expected = try await handle.captureState()
        let head = try #require(expected.head)
        let linked = sandbox.root + "/linked space\n雪"
        try await handle.addWorktree(at: linked, source: .newBranch(name: "topic", commit: head), expected: expected)
        try await repo.branch("available")
        try await handle.addWorktree(
            at: sandbox.root + "/existing", source: .existingBranch("available"), expected: handle.captureState())
        try await handle.addWorktree(
            at: sandbox.root + "/detached", source: .detached(head), expected: handle.captureState())
        let list = try await handle.worktrees()
        #expect(list.count == 4)
        #expect(list.first?.isMain == true)
        #expect(list.first?.branch == "main")
        #expect(list.first?.path == handle.path)
        #expect(list.first { $0.path == linked }?.branch == "topic")
        #expect(list.first { $0.name == "existing" }?.branch == "available")
        let detached = try #require(list.first { $0.name == "detached" })
        #expect(detached.branch == nil && detached.head == head)
        let linkedHandle = try await sandbox.engine.openRepository(at: URL(fileURLWithPath: linked))
        #expect(try await linkedHandle.worktrees() == list)
    }

    @Test func refusesOccupiedBranchesAndStaleCreationWithoutChangingCheckout() async throws {
        let (sandbox, repo, handle) = try await Ops.single()
        let expected = try await handle.captureState()
        let destination = sandbox.root + "/refused"
        await #expect(throws: GitCoreError.self) {
            try await handle.addWorktree(at: destination, source: .existingBranch("main"), expected: expected)
        }
        #expect(!FileManager.default.fileExists(atPath: destination))
        try await repo.commit("Advance")
        await #expect(throws: GitCoreError.self) {
            try await handle.addWorktree(at: destination, source: .detached(expected.head!), expected: expected)
        }
        #expect(!FileManager.default.fileExists(atPath: destination))
        #expect(try await handle.worktrees().count == 1)
    }

    @Test func lockUnlockMoveAndRemoveKeepBranch() async throws {
        let (sandbox, repo, handle) = try await Ops.single()
        let oldPath = sandbox.root + "/old"
        try await handle.addWorktree(
            at: oldPath, source: .newBranch(name: "topic", commit: try #require(handle.captureState().head)),
            expected: handle.captureState())
        var entry = try #require(try await handle.worktrees().last)
        try await handle.lockWorktree(entry, locked: true)
        entry = try #require(try await handle.worktrees().last)
        #expect(entry.locked != nil)
        await #expect(throws: GitCoreError.self) {
            try await handle.removeWorktree(entry, token: token(.removeWorktree(entry)))
        }
        await #expect(throws: GitCoreError.self) { try await handle.moveWorktree(entry, to: sandbox.root + "/moved") }
        try await handle.lockWorktree(entry, locked: false)
        entry = try #require(try await handle.worktrees().last)
        let newPath = sandbox.root + "/moved"
        try await handle.moveWorktree(entry, to: newPath)
        #expect(!FileManager.default.fileExists(atPath: oldPath))
        entry = try #require(try await handle.worktrees().last)
        #expect(entry.path == newPath)
        try await handle.removeWorktree(entry, token: token(.removeWorktree(entry)))
        #expect(try await handle.worktrees().count == 1)
        #expect(!FileManager.default.fileExists(atPath: newPath))
        #expect(try await repo.git("rev-parse", "--verify", "refs/heads/topic").isEmpty == false)
    }

    @Test func dirtyAndUntrackedFilesSurviveRemovalAttempt() async throws {
        let (sandbox, _, handle) = try await Ops.single()
        let path = sandbox.root + "/dirty"
        let state = try await handle.captureState()
        try await handle.addWorktree(at: path, source: .detached(state.head!), expected: state)
        let entry = try #require(try await handle.worktrees().last)
        let checkout = TestRepo(sandbox: sandbox, path: path)
        try checkout.write("a.txt", "unsaved\n")
        try checkout.write("untracked.txt", "keep me\n")
        await #expect(throws: GitCoreError.self) {
            try await handle.removeWorktree(entry, token: token(.removeWorktree(entry)))
        }
        #expect(try Ops.read(checkout, "a.txt") == "unsaved\n")
        #expect(try Ops.read(checkout, "untracked.txt") == "keep me\n")
    }

    @Test func mainCurrentWrongTokenAndChangedWorktreeAreProtected() async throws {
        let (sandbox, _, handle) = try await Ops.single()
        let main = try #require(try await handle.worktrees().first)
        await #expect(throws: GitCoreError.self) {
            try await handle.removeWorktree(main, token: token(.removeWorktree(main)))
        }
        await #expect(throws: GitCoreError.self) {
            try await handle.moveWorktree(main, to: sandbox.root + "/main-moved")
        }
        let state = try await handle.captureState()
        let path = sandbox.root + "/linked"
        try await handle.addWorktree(at: path, source: .detached(state.head!), expected: state)
        let entry = try #require(try await handle.worktrees().last)
        await #expect(throws: GitCoreError.self) {
            try await handle.removeWorktree(entry, token: token(.removeWorktree(main)))
        }
        let linked = try await sandbox.engine.openRepository(at: URL(fileURLWithPath: path))
        await #expect(throws: GitCoreError.self) {
            try await linked.removeWorktree(entry, token: token(.removeWorktree(entry)))
        }
        let checkout = TestRepo(sandbox: sandbox, path: path)
        try await checkout.commit("Changed elsewhere")
        await #expect(throws: GitCoreError.self) {
            try await handle.removeWorktree(entry, token: token(.removeWorktree(entry)))
        }
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test func pruningMissingEntriesRespectsLocksAndSnapshot() async throws {
        let (sandbox, _, handle) = try await Ops.single()
        let state = try await handle.captureState()
        let path = sandbox.root + "/missing"
        let lockedPath = sandbox.root + "/locked"
        try await handle.addWorktree(at: path, source: .detached(state.head!), expected: state)
        try await handle.addWorktree(at: lockedPath, source: .detached(state.head!), expected: state)
        let locked = try #require(try await handle.worktrees().first { $0.path == lockedPath })
        try await handle.lockWorktree(locked, locked: true)
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.removeItem(atPath: lockedPath)
        let list = try await handle.worktrees()
        #expect(list.first { $0.path == path }?.prunable != nil)
        try await handle.pruneWorktrees(list, token: token(.pruneWorktrees(list)))
        let after = try await handle.worktrees()
        #expect(after.count == 2)
        #expect(after.last?.path == lockedPath)
        await #expect(throws: GitCoreError.self) {
            try await handle.pruneWorktrees(list, token: token(.pruneWorktrees(list)))
        }
    }

    @Test func bareRepositoriesCanListAndAddWorktrees() async throws {
        let (sandbox, repo, _) = try await Ops.single()
        let path = try await repo.bareClone("bare.git")
        let handle = try await sandbox.engine.openRepository(at: URL(fileURLWithPath: path))
        #expect(try await handle.worktrees().first?.isBare == true)
        let state = try await handle.captureState()
        try await handle.addWorktree(
            at: sandbox.root + "/bare-checkout", source: .detached(state.head!), expected: state)
        #expect(try await handle.worktrees().count == 2)
    }
}
