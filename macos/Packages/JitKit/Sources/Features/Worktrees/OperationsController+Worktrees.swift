import AppKit
import Foundation
import GitCore
import Services

struct WorktreeCreationContext {
    let id = UUID()
    let commit: String
    let expected: RepoStateToken
    let branches: [String]
    let detached: Bool
}

extension OperationsController {
    func newWorktree(commit: String? = nil) {
        guard !session.isBusy, let repository = session.repository else { return }
        Task {
            do throws(GitCoreError) {
                let expected = try await repository.captureState()
                guard let start = commit ?? expected.head else {
                    throw GitCoreError.refused(summary: "Create a commit before adding a worktree.")
                }
                let worktrees = try await repository.worktrees()
                let occupied = Set(worktrees.compactMap(\.branch))
                let refs = try await repository.refs()
                sheet = .newWorktree(
                    WorktreeCreationContext(
                        commit: start, expected: expected,
                        branches: refs.refs.filter { $0.kind == .local && !occupied.contains($0.shortName) }.map(
                            \.shortName
                        ).sorted(),
                        detached: commit != nil))
            } catch { present(PresentableError.make(error)) }
        }
    }

    func openWorktree(_ worktree: WorktreeInfo) {
        model.open(URL(fileURLWithPath: worktree.path))
    }

    func worktreeIsOpen(_ worktree: WorktreeInfo) -> Bool {
        model.tabs.contains { tab in
            tab.path.map {
                URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
                    == URL(fileURLWithPath: worktree.path).resolvingSymlinksInPath().path
            } ?? false
        }
    }

    func lockWorktree(_ worktree: WorktreeInfo) {
        Task { handle(await session.lockWorktree(worktree, locked: worktree.locked == nil)) }
    }

    func moveWorktree(_ worktree: WorktreeInfo) {
        guard !worktreeIsOpen(worktree), let window = NSApp.mainWindow else { return }
        let panel = NSSavePanel()
        panel.title = "Move Worktree"
        panel.prompt = "Move"
        panel.nameFieldStringValue = worktree.name
        panel.directoryURL = URL(fileURLWithPath: worktree.path).deletingLastPathComponent()
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let destination = panel.url?.path else { return }
            Task { @MainActor in
                guard !self.worktreeIsOpen(worktree) else { return }
                self.handle(await self.session.moveWorktree(worktree, to: destination))
            }
        }
    }

    func removeWorktree(_ worktree: WorktreeInfo) {
        guard !worktreeIsOpen(worktree) else { return }
        confirm(
            ConfirmationRequest(
                action: .removeWorktree(worktree), title: "Remove Worktree “\(worktree.name)”?",
                context: worktree.path,
                changes: "Deletes this checkout folder and its worktree registration. The branch is kept.",
                losses: [
                    "Ignored files in this checkout folder are deleted.",
                    "Git will refuse removal if there are uncommitted changes, untracked files, submodules, or a lock.",
                ],
                recoverability: "Create another worktree from the branch or saved commit to restore a clean checkout.",
                recoveryValue: worktree.head, verb: "Remove Worktree"
            )
        ) { [weak self] token in
            guard let self, !self.worktreeIsOpen(worktree) else { return }
            Task { self.handle(await self.session.removeWorktree(worktree, token: token)) }
        }
    }

    func pruneWorktrees() {
        guard let repository = session.repository else { return }
        Task {
            do throws(GitCoreError) {
                let snapshot = try await repository.worktrees()
                let stale = snapshot.filter { !$0.isMain && $0.prunable != nil && $0.locked == nil }
                guard !stale.isEmpty else {
                    showToast(title: "No Stale Worktrees", message: "All worktree registrations are current.")
                    return
                }
                confirm(
                    ConfirmationRequest(
                        action: .pruneWorktrees(snapshot), title: "Prune \(stale.count) Missing Worktrees?",
                        context: stale.map(\.path).joined(separator: "\n"),
                        changes:
                            "Removes registrations for these missing checkout folders. Branches and locked worktrees are kept.",
                        recoverability:
                            "Reconnect removable drives before pruning. You can create a fresh checkout from a branch later.",
                        verb: "Prune Worktrees"
                    )
                ) { [weak self] token in
                    guard let self else { return }
                    Task { self.handle(await self.session.pruneWorktrees(snapshot, token: token)) }
                }
            } catch { present(PresentableError.make(error)) }
        }
    }
}
