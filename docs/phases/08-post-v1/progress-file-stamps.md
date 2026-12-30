# Phase 8 — File stamps

Status: implemented and verified locally (2026-12-30); unreleased. Branch: `perf/file-stamps`.
Spec: [P8.status.1](specs/P8.status.1-file-stamps.md). Decision: [ADR-0064](../../adr/0064-file-stamps.md).

## Implemented

- `ChangedFiles` and `FileStamp` in `GitCore`; `RepositoryHandle.read()` returns them with the status. The
  revision is no longer visible outside the handle, and `lastSnapshot()` is gone.
- `RepositorySession.status` and `.changedFiles` change separately; the tab callback fires only when the status
  or error changed. The changes panel and diff viewer reload by stamp.
- Fixed: a file edited while its row was off screen kept its old line counts (`+1` instead of `+3`).
- The tracked-path cache moved from the command palette into `GitCore`, valid until the index changes.

## Measured

Git processes per event, panel and diff open, in tests with real file-system events and in the debug app:

| Event | Before | After |
| --- | --- | --- |
| Ignored build file rewritten | 10 | 1 |
| Another changed file edited | 10 | 2 |
| The open file edited | 10 | 9 |

Status time with 10,000 changed files: 171–172 → 191–195 ms (p50). See `docs/performance.md`.

exFAT disk image: 20 of 20 quick same-size edits left size, inode and both timestamps unchanged. Stamps of a
just-edited file did not match each other there, and did 5 s later.

## Verified

- `ChangedFilesTests` (15) and `FileStampReloadTests` (12) pass, the random test also with 100 changes for two
  further seeds. Six deliberate defects were each caught by the random test.
- `FeaturesTests` without snapshots: 227 pass. `ServicesTests`: 251 pass. `DesignSystemTests`: 15 pass.
- Snapshots: the same 51 failures as an untouched export of `main` before this work on this host.
- `GitCoreTests` (519): 3 timing tests fail in the full run and pass alone. Two of them
  (`authFailureFailsFastWithoutPrompt`, `cloneAuthRequiredFailsFastNonInteractive`) fail the same way on the
  untouched export; `timeoutKillsProcessGroup` did not fail there but did in the full run before this work.
- Lint passes.

## Not done

- No network share was tested; the 60 s window for shares is untested against a real server.
- Changes to `~/.gitconfig`, included config files and a global attributes file show after ⌘R or a return to
  the tab.
