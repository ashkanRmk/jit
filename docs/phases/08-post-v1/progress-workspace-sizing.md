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

## Resolution follow-up

Found on 2026-12-30, after the pixel-grid fix: "Stage File", "Stage All Changes", "Unstage All Changes",
"Choose a profile to commit" and other labels were still blurred. The pixel-grid check only measured where
layers start, not how many pixels they were drawn with.

Causes and changes:

- **Labels of system controls.** SwiftUI draws text at the display's own scale and the zoom then stretches
  that bitmap; only text that went through `typeStyle`, `scaledFont` or `symbolSize` was drawn at its final
  size. `ZoomTypography.swift` adds `zoomedLabel()`, `zoomedButton(_:)`, `zoomedCheckbox()` and
  `ZoomedSpinner`, used at every such place in the workspace. The glass button roles use them too, and
  `secondaryGlassToggle()` keeps the pressed look of "Show Base".
- **Sheets and popovers** opened from the zoomed workspace inherited its zoom: `outsideWorkspaceZoom()`.
- **Labels cut short with room to spare** ("main" shown as "…"). SwiftUI rounds the leading edge of a text to
  a device pixel but not the trailing one, so a zoomed label lost up to half a pixel. `ZoomFontModifier` moves
  the text onto the grid. Rows of a `List` report positions in other units and need `zoomedListRow()`;
  `FilePathLayout` starts the file name on a whole pixel; `PixelAlignedLabel` and `PixelAlignedImageView` ask
  for their size again after a zoom change, which had left sidebar names as "L…al", even back at 100%.
- **Header heights** measured in SwiftUI are whole device pixels (`WholePixelHeight`). A diff header of
  74.5 pt at 75% on a 1× display never settled and AppKit ended the app during this work. The same steps did
  not reproduce it on commit `8048a4c`.
- The operation banner shortens its message in a narrow window, not its buttons.

Measured by `SharpnessTests`, which open real windows on real repositories, on a 1× and on a 2× display.
Before: 6 to 8 blurred elements on each screen at every zoom but 100%, and 62 of 504 test labels cut short.
After: none, in the new tab page, graph, search, file history, comparison, inspector, changes, conflict list,
diff (unified, split, full file, line selection, Markdown), blame, reflog, rebase editor, merge, resolver and
two sheets, and in windows 961, 1333, 1500 and 3440 points wide. The main screens run at all seven zoom
levels, the others at three. At 100%, 43 of the 51 compared snapshots differ from their references by exactly
as much as before; the reflog screens differ because its "Reference" label sits one pixel lower.

Not covered by the audit: the branch popover and sheets other than New Branch and Stash (all are presented
through `outsideWorkspaceZoom()`), and the loading and error overlay.

## Positions between pixels (2026-12-31)

The audit above compared resolutions only. A layer drawn at the right resolution is still blurred when it starts
between two device pixels, and pictures drawn inside a view's own bitmap are no layers at all. Extended with
positions and scrolled lists, it reported about 3,000 findings on the screens it had passed. Fixed:

- **Scrolled lists.** A list came to rest at a fraction of a pixel and all of it was blurred.
  `ScrollPixelAligner` moves it by less than a pixel, once, 100 ms after the last movement. No repeating timer, and a
  position the system restores is left alone.
- **Graph.** Discs, lines, bars and labels are computed in device pixels (`GraphPixels`), and author pictures are
  rendered at the size they have on the display instead of being scaled a second time.
- **Rows, cells, sidebar icons** start on a whole pixel (`PixelAligned…` views).
- **Segmented pickers, menus, text fields** place their labels on whole points of their own, so they are drawn
  unmagnified in the nearest system control size with a zoomed font (`zoomedControl()`). They no longer grow by
  exactly the zoom factor. The menu icons that failed `SharpnessTests` on macOS 26 are drawn this way too.
- **macOS 26 only** (found by CI): the system's button places its symbol between two pixels, so the sidebar's
  action buttons use `PixelAlignedSymbolButton`; and SwiftUI leaves some list rows where the previous zoom put
  them, so `ScrollPixelAligner` checks the rows after a zoom change. The outline of the system's glass panels
  (`CASDFElementLayer`) is a shape and not a bitmap; the audit skips it.
- **Operation messages** were squashed horizontally at every zoom but 100%.

Checked on a 1× and a 2× display. In the running app at 125% on the 1× display, the contrast between
neighbouring lines of the inspector's file list was measured at eight scroll positions. Before: 472 at rest and
227 to 454 when scrolled. After: 463 to 475 at all eight.

Local snapshots: 51 fail on this machine with and without this change. 36 of the 48 that report a number differ
from their references by exactly as much as before, the others by at most 0.04 percentage points more.

## The same window at every zoom (2026-12-31)

Spec: [P8.ux.6](specs/P8.ux.6-chrome-at-every-zoom.md). Reported: empty bands above the action bar, the sidebar and the
inspector while zoomed, a toolbar that changed with the zoom, narrow tabs, thick scroll bars. Causes, all found by
comparing a window with itself at another zoom or from the other side:

- **Empty bands.** AppKit tells a magnified view the toolbar's height in points it does not magnify, so the panes
  started too low by the zoom factor. The zoom view now starts below the toolbar.
- **Toolbar.** Its separator was switched on and off by the zoom, and a New Tab had no split view, so the logotype
  vanished and the tabs moved 140 pt. The tabs were measured before the toolbar had followed the sidebar and stayed up
  to 200 pt too narrow.
- **Panels** were squeezed at a high zoom and never got their width back; graph columns saved the table's own rounding
  as widths the user had chosen.
- **Scroll bars** appeared for a moment, or for good, over a fraction of a pixel. A short diff had both, because the
  height of its header was not counted.
- **Pixels.** Exact ties between two pixels were decided by floating-point noise; half-point lines came and went; and
  corrections added up. A level therefore looked different depending on where one came from.
- **Vibrancy.** Labels in the glass panels are blended by the window server, which under the zoom sometimes does not:
  one label was twice as bright at 90 %, the search field black.
- **System controls.** Another control size has another outline; a segmented picker's labels stop at 13 pt and the
  symbol of a borderless menu never changes.
- **Text fields.** SwiftUI remembers a font's line height under the address of a temporary font. When the address is
  used again, the field gets the old height: 17 pt instead of 23 at 150 %, in about one zoom step of seventy.

Tests: `WorkspaceChromeTests` (18), `GlassMenuTests`, `SidebarFilterTests` and `SlimScrollerTests` are new, and
`SharpnessTests` also fails on blended layers. All pass on a 1× and a 2× display. GitCore: 515 of 520 pass with two
processes at once; the other five hit time limits there and pass alone. Services 251 and DesignSystem 15 pass.
Snapshots: 48 differ on this machine, 51 without the change, none newly.

Longest pause between two frames, Release builds before and after in turn, same repository: a zoom step 67 to 128 ms
before and 83 to 132 ms after, a tab switch 54 to 101 ms and 72 to 90 ms, opening or closing a side panel 29 to
45 ms and 28 to 41 ms. No difference beyond the spread of the runs.

### The same on macOS 26

Written on macOS 27, where all of this passed. The CI runner has macOS 26 and a small screen, and found more:

- **The sidebar floats 8 pt inside its column** there, so the width of its view is not where it ends. Each time the
  width was saved and restored it lost those 8 pt, and the toolbar began too far left. Its edge is measured now.
- **Cells take their place from their column.** A table rounds the frames of cells to half points and does not always
  do it again after a zoom, so a cell could end a pixel before its row. The sidebar's single column collected the same
  rounding; it is fitted to the list, and the sidebar's edge to the pixels, at each level.
- **"…" beside Commit and in the Blame bar.** A menu with a glass style does not follow the zoom. It is a real glass
  button with the menu on top (`GlassMenu`), as high as its neighbours because its symbol is as high as a line of text.
- **The toolbar stayed behind from 150 to 125 %**, 73 pt too far right, in a window that is too low for the workspace
  (also on macOS 27). The toolbar listens to the split view's divider, which is as high at both levels there and so
  did not report a change. The zoom reports it now.
- **A sidebar title a pixel higher** after zooming out than after zooming in. AppKit rounds a label's height up to
  pixels where it is in the window, and rounding noise there made 16 points 17: at 3 of 1,000 places, on macOS 27 too.
- **The inspector a pixel wider** after zooming out than after zooming in, on a Retina display at 75 and 125 %. Its
  divider was allowed to be half a point off. It is placed on a pixel now, like the sidebar's.
- **Tabs half a point apart.** The toolbar rounds the width of an item up and centres a narrower view in it. The strip
  takes whole points.
- **Text fields in the panels blended with the glass.** SwiftUI has the system blend a field with what is behind a
  glass panel, and macOS 26 does so in some states of the window. The content has its own colors and needs no blending.
- **The commit panel 12 pt higher** at 100 % after 125 % (also on macOS 27, about one zoom step in a hundred). SwiftUI
  can give a field the line height of the last zoom's font, and only the filter fields were checked for it. Summary and
  Description are checked too now; Description by the number of lines its text has, because six lines at 125 % are as
  high as five at 150 %. Measuring again failed at times, because the next font was made at the address of the last one,
  under which SwiftUI remembers the height; the field gets a font of ours for it now, and 21,600 zooms were right.
- **A list blurred until the next zoom** when something put it back to where it had been scrolled, once. The aligner of
  the lists gave up at the first time; it does after the third now.
- **A list blurred while Jit was busy in the background** (also on macOS 27). The aligner waited in a sleeping task,
  which wakes on the pool of threads all background work shares. With every thread taken it came after 1.3 s instead of
  0.1 s, and until then the list stayed as the scroll had left it. The main run loop makes the delayed call now.
- **The main thread never came to rest at 125 %** in a window of 1180 × 760 with a wide inspector, on both kinds of
  displays: 60–99 % of a processor, with nothing to see. The system rounds the size of a segmented control to the
  pixels it is on, so the centered "Path / Tree" switch was one pixel wider on the grid than off it, and moving it onto
  the grid moved it off again. It takes its size from its cell now, which does not depend on the place, and no view is
  moved back and forth between the same two places more than a few times in a row. The sharpness check could not
  see this; it now also checks that every screen comes to rest at every zoom level.
- **The age of a commit covered its author.** The tag ("7 hours ago") belonged to the row and sat on whatever column came
  last. Since the columns fit the window that is the author, in a window of 1180 × 760 on nearly every row with a tag.
  The message column draws it now, and a long message ends before it.
- **CI runs that failed now and then** with lists 0.43, 0.13 or 0.03 px off. That is what the check's own scroll of
  7.3 pt leaves at 90, 125 and 110 %: these lists were not aligned yet, and 0.03 px was no rounding error. The main
  thread was held up for as long as 0.9 s at a time there, and the aligner needed it twice; it needs it once now. A
  test made it worse: it left two menus open, and as all tests share one process on CI, every later one ran inside
  their run loops (the sharpness tests took 226–256 s instead of 170–181 s). It clicks in a process of its own now.

Main thread per zoom step, Release builds, median of four runs each: 134 ms before all of this section, 140 ms after,
within the spread of the runs.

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
