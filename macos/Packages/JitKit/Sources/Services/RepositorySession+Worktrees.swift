import GitCore

extension RepositorySession {
    public func loadWorktrees() {
        guard let handle, lifecycle != .closed else { return }
        worktreeTask?.cancel()
        worktreeTask = Task { [weak self] in
            do throws(GitCoreError) {
                let list = try await handle.worktrees()
                guard let self, !Task.isCancelled, self.repository === handle else { return }
                self.worktrees = list
                self.worktreeError = nil
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.worktreeError = error
            }
        }
    }

    public func addWorktree(at path: String, source: WorktreeSource, expected: RepoStateToken) async -> Result<
        Void, PresentableError
    > {
        await perform("Create worktree", summarize: { _ in OperationSummary("Created worktree at \(path).") }) {
            handle, _ throws(GitCoreError) in try await handle.addWorktree(at: path, source: source, expected: expected)
        }
    }

    public func lockWorktree(_ worktree: WorktreeInfo, locked: Bool) async -> Result<Void, PresentableError> {
        await perform(
            locked ? "Lock worktree" : "Unlock worktree", refresh: [.config],
            summarize: { _ in OperationSummary(locked ? "Locked worktree." : "Unlocked worktree.") }
        ) {
            handle, _ throws(GitCoreError) in try await handle.lockWorktree(worktree, locked: locked)
        }
    }

    public func moveWorktree(_ worktree: WorktreeInfo, to path: String) async -> Result<Void, PresentableError> {
        await perform(
            "Move worktree", refresh: [.config], summarize: { _ in OperationSummary("Moved worktree to \(path).") }
        ) {
            handle, _ throws(GitCoreError) in try await handle.moveWorktree(worktree, to: path)
        }
    }

    public func removeWorktree(_ worktree: WorktreeInfo, token: ConfirmationToken) async -> Result<
        Void, PresentableError
    > {
        await perform("Remove worktree", summarize: { _ in OperationSummary("Removed worktree. Its branch was kept.") })
        {
            handle, _ throws(GitCoreError) in try await handle.removeWorktree(worktree, token: token)
        }
    }

    public func pruneWorktrees(_ snapshot: [WorktreeInfo], token: ConfirmationToken) async -> Result<
        Void, PresentableError
    > {
        await perform(
            "Prune worktrees", refresh: [.config],
            summarize: { _ in OperationSummary("Pruned missing worktree registrations.") }
        ) {
            handle, _ throws(GitCoreError) in try await handle.pruneWorktrees(snapshot, token: token)
        }
    }
}
