# ADR-0064: File stamps decide what a view reads again

- Status: accepted
- Date: 2026-12-30
- Phase: P8
- Requirements: §15.2–§15.4, §26; amends ADR-0007 (session properties), builds on ADR-0008 and ADR-0043

## Context
After every file-system event a visible tab runs `git status`. Its result carried the handle's revision, so it
never equalled the previous one, and every view that follows it reloaded: with the changes panel and a diff
open, one event cost 10 Git processes (1 status, 2 line counts, 7 diff), even when only an ignored build file
had been written. At the same time counts of rows that were off screen were never read again and stayed wrong.

Neither available signal says which file to read again:
- `git status` reports no identity for working-tree content. A second edit of a modified file gives the same
  record, and so does a second commit inside a submodule.
- File-system events are per directory (ADR-0008). An outside `git add` is reported as `.git` changed, which
  is indistinguishable from a config change.

Options: keep reloading on every event; publish a bare "something changed" tick beside the status (saves
redraws, but no Git process); hash the content of changed files (reads them all on every event); compare file
metadata.

## Decision
- `RepositoryHandle.read()` returns `RepositoryStatus` (branch, counts, operation) and `ChangedFiles` (the
  listed files, each with an opaque `FileStamp`) from the same `git status`. The revision is private to the
  handle. `RepositorySession` publishes them as two properties, each only when it differs.
- Views have one rule: remember the stamp, reload when it differs. What goes into a stamp is decided in
  `ChangedFiles.swift` only: the file's status record, its `lstat` metadata including the change time, HEAD,
  the repository's config and attributes files, and the `.gitattributes` files above it.
- A stamp that can't be trusted equals no other stamp, so the file is always read again: changed submodules,
  metadata that can't be read, and, on volumes other than APFS, files changed in the last 3 s (60 s on network
  shares, whose clock may differ). On exFAT 20 of 20 quick same-size edits left identical metadata.
- ⌘R, returning to the tab and dropped events renew every stamp.
- A stamp is never proof for a write. Line actions and discards still compare content through `SnapshotToken`
  and `DiscardToken` inside the write gate.
- `trackedPaths()` keeps its result while the index file's metadata is unchanged; its bounded cache moved
  from the command palette into `GitCore`.

## Consequences
- Git processes per event with panel and diff open: ignored file 10 → 1, another changed file 10 → 2, the
  open file 10 → 9. Measured in tests and in the debug app.
- A status costs one `lstat` more per changed file, off the main thread: 171 → 192 ms with 10,000 changed
  files, no measurable difference with 1,000 (release build, APFS).
- The stamp must cover everything `SnapshotToken` compares; otherwise an open diff keeps a stale token and its
  line actions are refused. `viewsAlwaysMatchAFreshReadAfterRandomChanges` checks this against real Git; it
  failed for each of HEAD, file metadata, change time, `.gitattributes` and `info/attributes` when removed.
- Git lists an untracked folder, not the files in it, and the folder's metadata doesn't change when one of them
  is edited. Such a folder's stamp therefore equals no other, and a file in it has its folder's stamp.
- A new view that shows a file's content follows `changedFiles`; one that shows counts or the branch follows
  `status`. Reloading on every event again would undo the gain without making anything more correct.
- Not covered until ⌘R or a return to the tab: changes outside the repository, such as `~/.gitconfig`,
  included config files and a global attributes file. Before, any later event picked them up.
- Revisit if Git reports working-tree identities in its status output.
