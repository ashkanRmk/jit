# Phase 8 — Post-V1: implementation backlog

> Status (2026-11-18): **reflog/recovery implemented in 0.0.7** ([report](progress-reflog.md)); remaining epics planned. Epics are independent units of work, each on branch `epic/<name>` with its own
> report `progress-<epic>.md` in this folder (template: [`../README.md`](../README.md)). Specs go in
> `specs/P8.<epic>.<k>-<slug>.md`. Read [`design.md`](design.md) first.

## 1. Preconditions

**For any epic**
- [ ] V1 released: `docs/phases/07-packaging-and-release/progress.md` shows the Phase 7 exit gate passed
      (or release blocked only on external credentials, with the owner's go-ahead to continue).
- [ ] P4 operation framework (risk classes, writer queue, `RepoRevision`, confirmation sheet, operation
      bar with continue/skip/abort) and P4 conflict resolver exist and are tested.
- [ ] P3 patch builder and `git apply --check` validation exist and are tested.
- [ ] P6 command palette exists (epics register their actions there).
- [ ] Bundled Git version recorded (ADR-0019); feature checks below use the *bundled* version.

**Epic dependencies (hard)**

| Epic | Requires |
|---|---|
| `reflog` | — |
| `reset` | `reflog` recommended (recovery wording); Phase 4 stash ("Stash first") |
| `tags` | — (`signing` optional) |
| `rebase-interactive` | `reflog`; helper binary from P5 (ADR-0016) |
| `commit-surgery` | `rebase-interactive` |
| `history-filters` | — |
| `worktrees` | 0.1.8: sidebar, create/open/move/lock/remove/prune; shared-writer and branch-occupancy presentation follow-ups remain ([guide](../../features/worktrees.md)) |
| `patches` | — |
| `remotes` | — |
| `branch-history` | `rebase-interactive`, `reflog` |
| `signing` | — |
| `submodules` | — |
| `lfs` | — |

Each epic's milestones follow: goal → tasks → files → tests → verification → done when. File paths
follow the module layout established in Phase 0 (ADR-0004); names below are indicative.

---

## 2. Milestones by epic

### Epic `stash` — moved to Phase 4

Implemented as Phase 4 milestones P4.15 (core) and P4.16 (UI); see that phase's implementation plan.

### Epic `reflog` — Reflog explorer & recovery

**P8.reflog.1 — Core reflog + recovery points**
- Tasks:
  - [x] `GitCore/Reflog/ReflogReader.swift`: paged reader, action classification from `%gs`.
  - [x] On-demand reachability for a page; `findUnreachable` (fsck) with cancel + progress.
  - [x] `RecoveryPoint` captures changed/deleted refs and removed stashes through the existing writer; private journal bounded to 50.
  - [x] ADR-0052 (0050 is occupied by author pictures).
- Tests: `reflogPageClassifiesActions`, `reflogMarksUnreachableAfterReset`,
  `findUnreachableListsDroppedStash`, `findUnreachableCancelsAndKillsProcess`,
  `recoveryPointRecordedForAmend`.
- Done when: tests pass; fsck cancellation leaves no child process (`pgrep` check in test).

**P8.reflog.2 — Reflog explorer UI**
- Tasks:
  - [x] Workbench mode + ref picker; virtualized entry list.
  - [x] Graph integration: temporary tip lane for an unreachable selection (dashed style token).
  - [x] Actions: create branch here, cherry-pick, compare, copy SHA; "Reset here" appears when `reset` exists.
  - [x] "Undo last operation" for session-recorded ops (through reset sheet once `reset` exists; until
        then offer "Create branch at previous state").
- Tests: UI `testRecoverCommitAfterHardResetViaBranch`; snapshot light/dark.
- Done when: demo — amend a commit, find the pre-amend commit in reflog, create a branch at it.

### Epic `reset` — Reset modes

**P8.reset.1 — Preview + execution**
- Tasks:
  - [x] `resetPreview` (files lost, unreachable commits count/subjects), `reset` for soft/mixed/keep/hard.
  - [x] "Stash first" chain in one writer job (abort reset if stash fails).
- Tests: `resetSoftKeepsIndexAndWorktree`, `resetMixedUnstages`, `resetKeepAbortsOnConflictingChanges`,
  `resetHardPreviewListsLostFiles`, `resetHardLeavesUntrackedFiles`, `resetStashFirstChainAtomic`,
  `resetRejectsStaleRevision`.

**P8.reset.2 — Reset UI**
- Tasks:
  - [x] Graph context submenu with per-mode explanations; destructive sheet for hard.
  - [x] Recovery info line from the recorded `RecoveryPoint`.
- Tests: UI `testHardResetSheetListsFilesAndOffersStash`; snapshots.
- Done when: demo — hard reset with "Stash first", then recover the commits from reflog.

### Epic `tags` — Tag management

**P8.tags.1 — Create/delete/push**
- Tasks:
  - [x] Name validation via `git check-ref-format "refs/tags/<name>"`.
  - [x] Lightweight + annotated create (message via 0600 temp file, tagger from profile snapshot env).
  - [x] Push one exact tag object, delete local (record direct object and target), leased remote deletion.
- Tests: `TagManagementTests` (14 real-repository tests, including parameterized cases).

**P8.tags.2 — Tag UI**
- Tasks:
  - [x] Shared creation sheet with multiline annotations, identity and remembered push choice.
  - [x] Distinct sidebar rows, on-demand popover/sheet details, exact-object actions and palette entries.
- Tests: `TagFeatureTests` (4 tests), `TagSnapshotTests` (12 image cases), native workflow.
- Completed locally/unreleased: create on an older commit, push to a bare remote, delete remotely with
  the local copy intact, delete locally and restore the exact annotation. [Report](progress-tags.md), ADR-0062.

### Epic `rebase-interactive` — Interactive rebase

Status: implemented locally/unreleased. [Report](progress-rebase-interactive.md); ADR-0059/0060.

**P8.rebase-interactive.1 — Spike + ADR-0059/0060**
- Tasks:
  - [x] Prototype helper-as-editor vs `exec` lines on a 50-commit fixture; record results.
  - [x] Decide empty-commit policy and `--update-refs` default; write ADR-0059, ADR-0060.
- ADRs and observed spike results are recorded locally; branch not yet merged.

**P8.rebase-interactive.2 — Plan, validation, helper**
- Tasks:
  - [x] `GitCore/Rebase/InteractiveRebase.swift`: `rebasePlan` (merge detection, published flags,
        unsupported reasons), `rebaseValidate`.
  - [x] `jit-git-helper` subcommands `sequence-editor` and `message-editor` in the `JitGitHelper`
        Swift target (amend ADR-0016); temp dir 0700.
  - [x] State-machine additions: interactive rebase, stopped-for-edit, progress from `msgnum`/`end`.
- Tests: `InteractiveRebaseTests` (17 tests): all actions, malformed/stale plans, identity, message
  quoting, private modes, conflicts, reopened edit/continue, skip/abort, unchanged stacked refs and
  empty-commit behavior. Exact results/caveats are in the report.

**P8.rebase-interactive.3 — Editor UI**
- Tasks:
  - [x] Focused editor: action pickers, drag + ⌥⌘↑/↓ reorder, letter shortcuts, inline reword editor,
        squash message preview, result preview graph, rewrite banner.
  - [x] Run with progress; resolver labels for rebase ours/theirs; edit-stop WD state; operation bar.
  - [x] Relaunch recovery: detect in-progress rebase and show Continue/Abort.
- Tests: `InteractiveRebaseFeatureTests`: reorder/reword execution, confirmation cancellation,
  model selection, actual conflict resolver → Continue/Abort, native NSItemProvider transfer. Four
  `InteractiveRebaseSnapshotTests` light/dark/opaque variants.
- Real-repository demo: mixed ten-commit workflow completed in integration tests. Native light/dark
  XCUITest acceptance covers both drag directions, keyboard reorder/literal typing, confirmation
  cancellation and execution. Live VoiceOver and release idle/memory benchmarks remain carry-overs.

### Epic `commit-surgery` — Direct commit actions

Status: Edit Message and Drop Commit implemented locally/unreleased. [Report](progress-commit-surgery.md),
[spec](specs/P8.commit-surgery.1-edit-message-and-drop.md), ADR-0063.

**P8.commit-surgery.1 — Edit Message and Drop Commit**
- [x] Immutable direct-action provenance and exact confirmation binding; older edits/drops generate
  validated rebase plans, HEAD messages use a message-only amend.
- [x] Single-commit graph menu actions, multiline editor, replacement-message review and destructive
  drop confirmation; known unsupported selections are disabled with explanations.
- [x] Reuse operation progress, conflict handling, Continue/Skip/Abort and persistent reflog recovery.
- Tests: `CommitSurgeryTests`, `CommitSurgeryFeatureTests`, `CommitSurgerySnapshotTests` and
  `CommitSurgeryNativeAcceptanceTests`; verification details and limits are in the report.

**Later slices — planned**
- Move up/down, graph drag reorder, squash/fixup target selection and split. No unimplemented action
  buttons are exposed in the graph menu.

### Epic `history-filters` — Additional filtering

**P8.history-filters.1 — Core filter mapping + ADR-0058**
- Tasks: `HistoryFilter` → argv mapping; layout cache keyed by filter; streaming pickaxe with cancel.
- Tests: `filterAuthorAndDateRange`, `filterPathsRewritesParentsConnectedGraph`,
  `filterFirstParentLanes`, `filterAncestryPath`, `filterPickaxeCancel`,
  `filterValuesNeverInterpretedAsOptions` (values starting with `-`).

**P8.history-filters.2 — Filter UI**
- Tasks: filter tokens, path drop target, per-tab persistence, filtered-mode header, simplified-edge style token.
- Tests: UI `testCombineFiltersAndClear`; snapshots; perf check below.
- Done when: demo — filter the 100k fixture by path + author + date and scroll at 60 FPS.

### Epic `worktrees` — Worktree manager

Delivered scope (0.1.8): [worktree guide](../../features/worktrees.md). The items below are the broader
planned epic; `CommonDirGroup`, per-common-dir ref-write coordination, occupancy badges and force-removal
support are not implemented by this release. Current removal safely refuses dirty worktrees.

**P8.worktrees.1 — Core + session model (proposed ADR-0053)**
- Tasks: porcelain parser; add/remove/lock/unlock/prune; `CommonDirGroup` invalidation; per-common-dir ref-write lock.
- Tests: `worktreeListParsesLockedPrunableDetached`, `worktreeAddNewBranch`,
  `worktreeRemoveDirtyRequiresForce`, `refChangeInOneWorktreeInvalidatesSiblingSession`,
  `concurrentRefWritesAcrossWorktreesSerialized`.

**P8.worktrees.2 — UI**
- Tasks: sidebar section, add sheet, open-in-tab, "checked out in ‹path›" badges, destructive remove sheet.
- Tests: UI `testAddWorktreeOpensTab`, `testCheckoutBranchUsedByWorktreeDisabled`.
- Done when: demo — create a worktree for a branch, commit in it, see the graph update in the main tab.

### Epic `patches` — Patch workflows

**P8.patches.1 — Create & apply core**
- Tasks: format-patch, diff export, selection export (P3 builder), apply check report, apply/`am` with
  AM state machine, temp file hygiene; ADR-0054.
- Tests: `exportCommitsThenAmReproducesTrees`, `exportSelectionAppliesCleanly`,
  `applyCheckReportsPerFileFailure`, `applyIsAtomicOnFailure`, `applyThreeWayFallbackConflict`,
  `amConflictContinueAndAbort`, `binaryPatchRoundtrip`.

**P8.patches.2 — UI + sharing**
- Tasks: export menus, share picker, drop-to-apply, preview sheet, `PatchSharingProvider` with local providers only.
- Tests: UI `testDropPatchShowsPreviewAndApplies`; snapshots.
- Done when: demo — export 3 commits, share via AirDrop/Mail picker (shown, not sent), apply the series to another clone.

### Epic `remotes` — Advanced remote management

**P8.remotes.1 — Core**
- Tasks: config-based remote parser; add/rename/set-url(push)/remove; prune dry-run + run; URL validation and credential stripping.
- Tests: `remoteAddRejectsEmbeddedCredentials`, `remoteRenameMovesTrackingRefs`,
  `remoteRemoveReportsDeletedRefs`, `remotePruneDryRunMatchesRun`, `remoteSeparatePushUrl`.

**P8.remotes.2 — UI**
- Tasks: remotes section, edit sheets, destructive remove/prune sheets, "changes repository configuration" note.
- Done when: demo — add a second remote, set a separate push URL, prune stale branches.

### Epic `branch-history` — Advanced branch manipulation

**P8.branch-history.1 — Core**
- Tasks: force-move branch with preview, `rebase --onto`, squash-branch plan, `git cherry` comparison,
  force-with-lease push path (lease SHA from last observed tracking ref, `--force-if-includes` when supported).
- Tests: `forceMovePreviewListsLostCommits`, `rebaseOntoRange`, `squashBranchSingleCommitSameTree`,
  `cherryMarksEquivalentPatches`, `forceWithLeaseRejectedWhenRemoteMoved` (local bare remote).

**P8.branch-history.2 — Graph drag & drop**
- Tasks: drag branch label onto commit → popover actions; compare-branches view; force-push sheet.
- Tests: UI `testDragBranchOntoCommitRebase`, `testForcePushSheetShowsReplacedCommits`.
- Done when: demo — rebase a feature branch by drag, publish with force-with-lease, see a rejected lease handled.

### Epic `signing` — Signing configuration

**P8.signing.1 — Core**
- Tasks: per-invocation signing config from profile; key discovery (GPG colons output, SSH pubkeys);
  verification on selection; app-managed allowed-signers file; ADR-0055.
- Tests: `sshSignedCommitVerifiesWithAllowedSigners` (test key generated in fixture),
  `gpgMissingReportsActionableError`, `signingFailureDoesNotCreateUnsignedCommit`,
  `globalGitconfigUnchangedAfterSignedCommit`. GPG tests skipped only when `gpg` absent, with recorded reason.

**P8.signing.2 — UI**
- Tasks: profile signing section, composer indicator, commit-details signature status, tag signing toggle.
- Done when: demo — SSH-signed commit and tag with the active profile; status shows "Good signature".

### Epic `submodules` — Submodule management

**P8.submodules.1 — Core (ADR-0056)**
- Tasks: porcelain v2 submodule fields; status/update/init/sync/add/deinit; path safety checks; Git version gate.
- Tests: `statusReportsSubmoduleNewCommits`, `updateInitRecursive`, `refusesPathEscape`,
  `refusesSymlinkedSubmodulePath`, `cloneDoesNotRecurseByDefault`, `deinitDirtyRequiresConfirmation`.

**P8.submodules.2 — UI**
- Tasks: WD rows, pointer diff with commit list, sidebar section, open as tab, clone toggle.
- Done when: demo — clone a repo with submodules, init on demand, view a pointer change, open the submodule tab.

### Epic `lfs` — Git LFS

**P8.lfs.1 — Spike + ADR-0057**
- Tasks: bundle-vs-detect evaluation (size, signing, notarization, licensing); filter policy write-up.

**P8.lfs.2 — Core**
- Tasks: detection; pointer parsing; track/untrack; fetch/pull/prune with progress/cancel; locks via helper credentials;
  safe reads without LFS.
- Tests: `pointerFileParsed`, `trackUpdatesGitattributesOnly`, `readsWorkWithoutLfsInstalled`,
  `fetchCancelKillsProcess` (local LFS test server or skip with reason).

**P8.lfs.3 — UI**
- Tasks: LFS object card in diff, banner when missing, actions menu, locks list.
- Done when: demo — repo with LFS images: pointer cards, fetch objects, image preview, lock/unlock (where server supports).

---

## 3. Test plan summary

- Every epic adds `GitCore` integration tests (Swift Testing, `swift test`) on real temp repositories
  built with `GitTestKit`; remote
  scenarios use local bare repositories (and a local HTTP server where auth/LFS is required).
- Destructive and rewrite tests assert byte-identical unrelated content (files, index entries, refs not
  targeted) — same helper as P3/P4 (`assertUnrelatedUnchanged`).
- Each epic adds UI tests for its demo flow and snapshot tests for new screens in light, dark and
  Reduce Transparency (where the screen has glass chrome).
- Relaunch-in-the-middle tests for every new multi-step state (interactive rebase, `am`, sequencer).
- Tests that need external tools (`gpg`, `git-lfs`) skip only with an explicit recorded reason.

## 4. Performance checks (per epic, release build)

| Check | Budget |
|---|---|
| Idle CPU with the epic's views open, after settling | No regression vs V1 (0.0–0.2 %) |
| New FSEvents subscriptions | None beyond existing per-repo stream (filter paths, don't add streams) |
| Reflog page / stash list / worktree list load | < 100 ms on the 100k fixture |
| Rebase plan for 50 commits incl. published detection | < 150 ms |
| Filtered graph scrolling | 60 FPS on the 100k fixture |
| Memory with epic views open | < +15 MB over V1 typical-repo figure |

Record numbers in `progress-<epic>.md` with machine, macOS, Git version and method.

## 5. Docs to update (per epic)

- `docs/product.md` (feature now real), `docs/architecture.md` (new operation kinds/states),
  `docs/security.md` (new untrusted inputs, helper usage), `docs/design-system.md` (new tokens),
  `docs/roadmap.md` (epic status), ADRs listed in design §6, README feature list.

## 6. Exit checklist (per epic)

- [ ] All epic milestones done or carried over with reason.
- [ ] Demo in "Done when" performed against real repositories; screenshots light/dark saved in
      `screenshots/<epic>/`.
- [ ] Destructive/rewrite operations show the §16.3 sheet and record a `RecoveryPoint`.
- [ ] No new background activity; idle CPU re-measured.
- [ ] Actions registered in menus, context menus and command palette; keyboard + VoiceOver checked.
- [ ] New UI follows the ADR-0006 glass/content split (glass only on sheets/popovers/panels/chrome;
      lists and editors opaque); checked with Reduce Transparency.
- [ ] ADRs written; docs updated; nothing unbuilt shown as working.
- [ ] Roadmap §9 phase exit gate items satisfied for this epic's scope.
- [ ] `progress-<epic>.md` finalized; PR `Epic — <name>` opened to `main`.
