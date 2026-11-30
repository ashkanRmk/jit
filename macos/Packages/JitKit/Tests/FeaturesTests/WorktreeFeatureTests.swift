import AppKit
import GitCore
import GitTestKit
import Services
import Testing

@testable import Features

@MainActor @Suite(.serialized) struct WorktreeFeatureTests {
    @Test func sidebarListsFiltersAndMarksCurrentWorktree() async throws {
        let sandbox = try GitSandbox()
        let repo = try await sandbox.makeRepository()
        try await repo.commit("Initial")
        let linked = sandbox.root + "/checkout"
        try await repo.git("worktree", "add", "-b", "feature-topic", "--", linked)
        let handle = try await sandbox.engine.openRepository(at: URL(fileURLWithPath: repo.path))
        let worktrees = try await handle.worktrees()
        let refs = try await handle.refs()
        let roots = NavigatorTreeBuilder.build(refs, worktrees: worktrees, currentPath: linked)
        let section = try #require(roots.first { $0.kind == .section(.worktrees) })
        #expect(section.refCount == 2)
        let current = try #require(section.children.first { $0.worktree?.path == linked })
        let last = try #require(worktrees.last)
        #expect(current.kind == .worktree(last, current: true))
        for query in ["feature-topic", "checkout", linked] {
            let filtered = NavigatorTreeBuilder.build(refs, filter: query, worktrees: worktrees, currentPath: linked)
            #expect(filtered.first { $0.kind == .section(.worktrees) }?.children.count == 1)
        }
        let cell = WorktreeNavigatorCell()
        cell.configure(last, current: true)
        #expect(cell.toolTip?.contains("feature-topic") == true)
        #expect(cell.toolTip?.contains(linked) == true)
    }

    @Test func creationExcludesOccupiedBranchesAndOpenActionSelectsCheckoutTab() async throws {
        _ = NSApplication.shared
        let sandbox = try GitSandbox()
        let repo = try await sandbox.makeRepository()
        try await repo.commit("Initial")
        try await repo.branch("available")
        let linked = sandbox.root + "/checkout"
        try await repo.git("worktree", "add", "-b", "occupied", "--", linked)
        let model = ClosedTabDeallocatesTests.makeModel(sandbox)
        model.restore(nil)
        model.setForeground(true)
        model.open(URL(fileURLWithPath: repo.path))
        await model.settleOpen()
        let tab = try #require(model.activeTab)
        let session = try #require(tab.session)
        await session.settle()
        let controller = OperationsController(session: session, model: model)
        controller.newWorktree()
        #expect(await ClosedTabDeallocatesTests.waitUntil { controller.sheet != nil })
        guard case .newWorktree(let context) = controller.sheet else {
            Issue.record("Expected worktree creation sheet"); return
        }
        #expect(context.branches == ["available"])
        #expect(context.detached == false)
        let handle = try #require(session.repository)
        let entry = try #require(try await handle.worktrees().first { $0.path == linked })
        controller.cancelSheet()
        controller.openWorktree(entry)
        await model.settleOpen()
        #expect(model.activeTab?.path == URL(fileURLWithPath: linked).resolvingSymlinksInPath().path)
        #expect(controller.worktreeIsOpen(entry))
        let count = model.tabs.count
        controller.openWorktree(entry)
        await model.settleOpen()
        #expect(model.tabs.count == count)
        for tab in model.tabs { tab.session?.close() }
    }
}
