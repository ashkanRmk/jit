# Worktree management

Available in the **0.1.8** source. Choose **Repository → Create Worktree…** or click **+** beside **Worktrees** in the sidebar. The command is also available in the command palette (**⌘K**).

Choose a new branch, an available local branch, or a detached commit; select a destination and whether to open the new checkout. Filter the sidebar by folder, branch or path. Double-click a worktree to open or select its tab. Right-click it for folder, Terminal, copy-path and management actions. A worktree lock protects an offline checkout from pruning; it does not prevent editing its files.

Implements the post-V1 worktree manager in master-prompt §22, using native sidebar rows and operation sheets (§4.3, §23).

- List the main checkout and linked worktrees, with branch/detached HEAD, current checkout, lock and stale state. Filter by folder, branch or path. Double-click opens a worktree as a repository tab.
- Create from a new branch, an available local branch, or a detached commit. Choose a destination and optionally open it after creation. Existing graph/branch creation entry points use the same sheet.
- Context actions: open, reveal in Finder, open Terminal, copy path, move, lock/unlock, remove; section actions: create, refresh, prune missing worktree registrations.
- Never force checkout or removal. Main/current worktrees cannot be moved or removed. Removal requires a specific confirmation, retains branches, and delegates dirty/untracked/submodule refusal to Git. Pruning confirms the exact stale registration list and respects locks.
- Mutations run through RepositoryHandle's write gate, revalidate the prepared worktree metadata, and report errors through OperationCenter. Creation also validates RepoStateToken. Filesystem events and activation refresh the list; no polling.
- Tests use real temporary repositories, including paths with whitespace/newlines, detached/bare repositories, branch occupancy, dirty/locked/main/current refusal, stale snapshots, move and prune.

## Verification

- 64 targeted Swift Testing tests passed across GitCore, Services and Features, including worktree mutations/refusals, discovery, branch graph actions, sidebar filtering/current markers, tab opening, command registry and filesystem-driven refresh.
- Debug app build and the full `scripts/build/lint.sh` passed.
- Exercised creation and opening linked worktrees in the running app, inspected Repository/context menu actions and the nested native destination picker. Reviewed real light/dark window captures (`build/qa/worktrees-{light,dark}.png`, local ignored artifacts).
- Move/remove are disabled while that checkout is open in a Jit tab; close the tab before managing its folder. Worktree locks protect offline checkouts from pruning. Ignored files are included when a confirmed clean checkout folder is removed.

Release-candidate packaging, full functional test counts, baseline snapshot limitations and publication prerequisites are recorded in the [0.1.8 verification report](../releases/v0.1.8-verification.md).

## Follow-ups

The Phase 8 design also proposes per-common-directory ref-write coordination, sibling-session grouping, and branch-row occupancy badges. These remain follow-ups; current worktree mutations reuse each handle’s write gate, exact worktree snapshots, Git’s branch-occupancy protections, and filesystem-driven invalidation. Force removal is intentionally absent; commit or stash changes, unlock, and close the checkout’s tab before removing it.
