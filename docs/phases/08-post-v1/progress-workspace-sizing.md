# Workspace sizing and branch cleanup

Implemented on 2026-11-18; included in the [0.0.9 test build](../../releases/v0.0.9.md).
Acceptance plan: [P8.ux.5](specs/P8.ux.5-workspace-sizing-and-branch-cleanup.md).

## Behavior

- Dragged graph widths survive fitting, refresh and serialization. The branch column can narrow to
  40 logical points. Long labels truncate; horizontal scrolling handles large preferred widths.
- The Remote section contains Git's cached remote-tracking refs. Fetch now prunes by default, the remote
  row has a refresh button, and Fetch All actually targets all remotes rather than selecting origin.
- Individual local branches without a cached remote counterpart show a trash button. Existing deletion
  confirmation and unmerged-commit review remain in use.
- Local and Remote header trash buttons prepare bulk cleanup. Refresh/prune all remotes, read live heads
  from every remote, and protect same-named remote branches and differently named configured upstreams,
  even outside narrow fetch refspecs. An unavailable remote aborts preparation.
- Bulk confirmation lists the exact merged local branches to delete. Current/worktree and unmerged
  branches are retained. Verify the confirmation token, recheck live remote eligibility and validate the
  repository snapshot before deletion. Merged branches are found in one Git query, avoiding one process
  per branch. An unborn HEAD keeps local branches. No remote branch is deleted by cleanup.
- View menu zoom is persisted at 75/80/90/100/110/125/150%. ⌘+ and ⌘= zoom in, ⌘− zooms out, ⌘0 resets.
  Code-only text sizing remains available without conflicting shortcuts. System menus and window controls
  keep native sizing. The workspace scrolls when it cannot fit at the chosen scale.
- Native drawing uses the canvas scale. SwiftUI hosting boundaries cancel that transform and apply it
  inside SwiftUI, preserving gesture coordinates. Flexible header widths remain independent of their
  previous layout so zooming back out cannot push the split view or sidebar outside the window.

## Verification

Real temporary repositories and local bare remotes cover prune, merged/local-only cleanup, unmerged and
worktree protection, renamed upstreams, multiple remotes, narrow refspecs, stale confirmation, newly
published branches, unavailable remotes and confirmation mismatch. The UI tests exercise actual graph
mouse dragging, deletion confirmation/cancel/confirm, zoom shortcuts and persisted preferences.

Layout coverage renders light and dark at 960/1180/1600-point windows and 75/100/150% zoom (18 combinations).
Assertions check physical scale, split-pane separation, toolbar exclusion, left canvas alignment and split
view containment. A pointer regression sends mouse events at the drawn SwiftUI button at all three scales.
Set `JIT_UI_EVIDENCE_DIR` to export the PNGs from `WorkspaceInteractionTests`.

The full package run executed 932 tests. Its only serial-run failures were seven credential/signature tests
(10 assertions): this Command Line Tools version loads tests into Apple's signed `swift-test` process,
while those tests expect an ad-hoc development host. All 14 credential/signature-related tests pass when
the same built test bundle is loaded into a temporary unsigned Swift Testing launcher. No authentication
or signature protections were changed.

After the final sizing fixes, 230 UI/design-system/branch-cleanup tests in 48 suites passed. The final
cleanup and interaction regression run passed all 13 tests, including an unborn HEAD and batched merged-ref
lookup. The Features target compiled successfully. Formatting/architecture lint and `git diff --check`
passed. All 18 light/dark layout captures were generated and reviewed; the final live pass confirmed Fetch
at 150% and restored the sidebar and graph correctly at 100%.

During initial verification, the normal full-Xcode app build was unavailable: Xcode's license was not
accepted and XcodeGen was absent. Release verification below supersedes those initial toolchain limits.
A temporary Debug QA app was linked directly from the package objects and the real app entry sources with
the available macOS 26.5 SDK; it was exercised against an isolated temporary repository and bare remote.
The live checks cover pruning, both confirmation sheets, zoom shortcuts, pointer targets and diff navigation.

The Command Line Tools also lack SwiftUI's macro plugin. Three existing `@Entry` environment properties
use equivalent explicit EnvironmentKey implementations so the available SDK can compile the package.

For this host, package compilation used the native SwiftPM driver, the macOS 26.5 SDK, the installed Testing
framework search path and its TestingMacros plugin. Standard development commands remain documented in README.

## Zoom sharpness follow-up

The enlarged SwiftUI text and SF Symbols used a visual scale of their original glyphs, making the inspector,
file paths and command bar softer than native controls. Typography now resolves the actual destination font
size. A single-child layout reports the original logical dimensions and preserves first/last text baselines;
an inverse glyph transform cancels the enclosing canvas transform. Nested text styles apply that layout
compensation only once. No offscreen drawing group or bitmap enlargement is introduced.

The hosting boundary passes the workspace zoom through the design-system environment. Token typography,
SF Symbols, file-path fonts, commit fields, avatar initials and profile initials use the same renderer.
Regression coverage reads the resolved native font sizes at all seven zoom levels, checks nested styles and
multiline first-baseline alignment, and clicks styled buttons at every zoom level. The existing 18 light/dark
size/zoom combinations are rendered again to check the resulting layout.

Sharpness verification: 233 UI/design-system/cleanup tests in 49 suites passed, along with formatting and
architecture lint. The live 150% view was reviewed for inspector headings, author details, file paths and
command-bar symbols; Path/Tree interaction and zoom reset were exercised. The rebuilt QA app remains open
on the repository for review. All seven zoom steps retain correct styled-button pointer targets.

## Pixel-grid follow-up

Found on 2026-12-30 on a 3440×1440 display at 1× backing scale: at every zoom level but 100%, part of
the sidebar, the commit inspector and the command bar was soft, and at 90% the app aborted at launch
with a commit selected (`NSGenericException`: more layout passes than views in the window).

Cause: the zoom is a geometric magnification, so the device scale is zoom × backing scale. Views are
laid out in whole points; at a fractional device scale their layers start between device pixels and
Core Animation resamples them. Auto Layout rounds alignment rects to the magnified pixel grid but
then adds each control's alignment insets in points, which moves labels, image views and borderless
buttons off the grid again. In `NavigatorCellView` the trash button's frame flipped between two
rounding results on every pass, which is the 90% abort.

Changes:

- `DesignSystem/PixelGrid.swift`: `NSView.devicePixelsPerPoint` and `pixelAligned(_:)` for lengths,
  rects (relative to the view's own origin, because ancestors move during a zoom change) and insets;
  `PixelAlignedLabel`, `PixelAlignedImageView`, `PixelAlignedTableRowView`, `PixelAlignedTableCellView`.
- Sidebar: row heights, row and cell frames, section backgrounds and the disclosure cell are aligned;
  the trash button is placed in `layout()` rather than by constraints. The graph table aligns its row
  and header heights. Both re-align when the window, the backing scale or the zoom changes.
- SwiftUI hosts: the host's physical size is rounded to backing pixels, and `displayScale` is
  multiplied by the zoom for every workspace view (it was the inspector only) and divided again inside
  the font-scaled content. `WorkspaceZoomAware.ownsZoomOfSubviews` stops the zoom walk at a host.

Measured with the app's own window contents, 1180×760, commit selected: drawn layers whose origin is
between device pixels, before → after.

| Zoom | 1× display | 2× display |
| --- | --- | --- |
| 75% | 76 → 16 of 297 | 60 → 14 of 297 |
| 80% | 100 → 21 of 279 | — → 21 of 283 |
| 90% | abort at launch (3 of 3) → 20 of 261 | — → 17 of 269 |
| 100% | 8 → 1 of 248 | — → 0 of 248 |
| 110% | 91 → 20 | — → 18 of 232 |
| 125% | 63 → 14 of 200 | 52 → 12 of 200 |
| 150% | 51 → 12 of 185 | — → 0 of 185 |

The fixed build also launched without an abort at 960×640, 1400×900 and 2000×1100 on the 1× display
at all six non-100% levels (18 launches), and three times at 90%. "—" was not measured.

Not fixed: the layers that remain are inside system controls (the search field's label and button,
the segmented picker, SF Symbol image layers with fractional natural sizes), and at 80/90/110% a text
label keeps a fractional height with its top edge aligned.

Tests: `PixelGridTests` checks the helper at every zoom level and, in a real window on a real
repository, that sidebar rows, graph rows, navigator cells, labels, image views and cell buttons sit
within 0.01 device pixel of the grid at all seven levels. `PixelGridTests`, `ZoomTypographyTests` and
`WorkspaceInteractionTests` pass (10 tests). Lint passes. The full package run recorded 58 issues,
none new. 51 are snapshot comparisons that fail identically on an untouched export of `HEAD` on this
host: 47 of the 51 rendered images are pixel-identical between the two trees, three graph images
differ by at most 2 of 255 levels in a strip under the toolbar, and one command-palette image differs
in a 66×32-pixel box in the window's top-left corner. The other seven (four in `WorkingDirectoryTests`,
one each in `ProcessRunnerTests`, `FrameworkTests` and `RemoteOperationTests`, all waits or time
budgets) passed when re-run alone.

## 0.0.9 release verification

Full Xcode 27.2 and XcodeGen became available for release verification, superseding the initial CLT-only
limitations above. The clean Release archive contains version 0.0.9 (9), source `22604c9c1a`. All 25 app
tests passed. Native verification launched the packaged Release app, checked About, enlarged the workspace
to 150%, reviewed the sharp rendering and reset to 100%. The Release app remains open with isolated support
files; the user's repositories were not mutated by the smoke check.

- Full serial package run: **936 tests reported**, including **21 enterprise-rig skips**. **914 passed**;
  the existing `ProcessRunnerTests.noThreadBlockedWhileWaiting` OS-thread-count assertion failed.
  The 244 Services, 211 Features and 15 DesignSystem tests reported success; GitCore reported 466
  tests with that one failure.
- Isolated rerun: all **7 installer tests passed**, including the updated fixtures; **16 of 17 process-runner
  tests passed**. The thread-count assertion also failed in isolation (37 additional OS threads against
  a limit of 32; 48 in the broad run). The independent task responsiveness probe passed in both runs.
  Process-runner code and its assertion were not changed. This remains a known test failure on this host,
  previously seen during 0.0.8 verification, rather than a claim of a fully green package run.

Formatting/architecture lint and diff checks passed. Bundled Git passed all 18 relocation/workflow/network
checks. All expected ad-hoc DMG validation checks and the asset checksum manifest passed. Artifact hash,
size and source provenance are recorded in the [0.0.9 notes](../../releases/v0.0.9.md).
