import AppKit
import DesignSystem
import GitCore
import GitTestKit
import Services
import SwiftUI
import Testing

@testable import Features

/// Every element of every workspace screen is drawn at the resolution it is shown at, at every zoom level.
/// It also starts on a whole device pixel. (Rows and hosts: `PixelGridTests`; the graph's own drawing:
/// `GraphSharpnessTests`.)
@MainActor @Suite(.serialized) struct SharpnessTests {
    @MainActor struct Stage {
        let controller: MainWindowController
        let window: NSWindow
        let viewport: WorkspaceZoomView
        let model: AppModel

        init(_ sandbox: GitSandbox, size: NSSize = NSSize(width: 1500, height: 900)) throws {
            _ = NSApplication.shared
            model = ClosedTabDeallocatesTests.makeModel(sandbox)
            model.restore(nil)
            controller = MainWindowController(model: model)
            controller.showActiveTab()
            controller.showWindow(nil)
            window = try #require(controller.window)
            window.alphaValue = 0
            // The real pointer may be over the invisible window: nothing in it may answer.
            window.ignoresMouseEvents = true
            window.setContentSize(size)
            // JIT_TEST_BACKING_SCALE=1|2 picks a display (both kinds matter; a Mac may have only one).
            if let scale = ProcessInfo.processInfo.environment["JIT_TEST_BACKING_SCALE"].flatMap(Double.init),
                let screen = NSScreen.screens.first(where: { $0.backingScaleFactor == scale })
            {
                window.setFrameOrigin(screen.visibleFrame.origin)
            }
            viewport = controller.workspace
            model.stayInForeground()
        }

        func open(_ repo: TestRepo) async throws -> WorkbenchController {
            model.open(URL(fileURLWithPath: repo.path))
            await model.settleOpen()
            let controller = controller
            #expect(await ClosedTabDeallocatesTests.waitUntil { controller.activeWorkbench != nil })
            return try #require(controller.activeWorkbench)
        }

        /// Whether the main thread has nothing left to do. A view that is laid out over and over keeps it busy all the
        /// time and looks the same in every picture.
        func comesToRest() async -> Bool {
            func used() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }
            for _ in 0..<20 {
                let (start, before) = (Date(), used())
                await ClosedTabDeallocatesTests.spin(50)
                if used() - before < Date().timeIntervalSince(start) / 2 { return true }
            }
            return false
        }

        /// Checks the window, its sheets and its popovers at every zoom level, changing the zoom live.
        func audit(
            _ screen: String, levels: [PreferencesStore.ZoomLevel] = PreferencesStore.ZoomLevel.allCases,
            atLeast minimum: Int = 12
        ) async {
            for level in levels {
                model.preferences.zoomLevel = level
                #expect(await ClosedTabDeallocatesTests.waitUntil { abs(viewport.zoomFactor - level.factor) < 0.001 })
                for _ in 0..<3 {
                    window.layoutIfNeeded()
                    await ClosedTabDeallocatesTests.spin(60)
                }
                SharpnessAudit.scrollABit(in: window)
                window.layoutIfNeeded()
                await ClosedTabDeallocatesTests.spin(200)  // `ScrollPixelAligner.delay`
                #expect(await comesToRest(), "\(screen)-\(Int(level.factor * 100)): laid out without end")
                let windows = [window] + window.sheets + (window.childWindows ?? [])
                for (index, shown) in windows.enumerated() where index == 0 || shown.isVisible {
                    var (soft, drawn) = SharpnessAudit.softLayers(in: shown)
                    if !soft.isEmpty {
                        // A view may still be redrawing at the new zoom: only what stays soft counts.
                        await ClosedTabDeallocatesTests.spin(400)
                        (soft, drawn) = SharpnessAudit.softLayers(in: shown)
                    }
                    let name = "\(screen)\(index == 0 ? "" : "-window\(index)")-\(Int(level.factor * 100))"
                    SharpnessAudit.writeEvidence(soft, of: shown, name: name)
                    #expect(
                        soft.isEmpty,
                        "\(name): \(soft.count) blurred\n\(soft.map(\.description).joined(separator: "\n"))")
                    #expect(
                        drawn >= (index == 0 ? minimum : 5),
                        "\(name) drew \(drawn) layers: was the screen shown at all?")
                    let blended = SharpnessAudit.blendedLayers(in: shown)
                    #expect(blended.isEmpty, "\(name): \(blended.joined(separator: ", "))")
                    let cut = SharpnessAudit.needlesslyCutLabels(in: shown)
                    #expect(cut.isEmpty, "\(name): \(cut.joined(separator: ", "))")
                }
            }
        }
    }

    static func settled(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async {
        #expect(await ClosedTabDeallocatesTests.waitUntil(condition), sourceLocation: sourceLocation)
    }

    static func repository(_ sandbox: GitSandbox) async throws -> TestRepo {
        let repo = try await sandbox.makeRepository("sharpness")
        // Enough commits and files (below) that every list scrolls.
        for index in 1...30 { try await repo.git("commit", "-q", "--allow-empty", "-m", "Change \(index)") }
        try repo.write("code.swift", (1...40).map { "let value\($0) = \($0)" }.joined(separator: "\n") + "\n")
        try repo.write("notes.md", "# Notes\n\nSome *text*.\n\n- one\n- two\n\n```\ncode\n```\n")
        try await repo.commit("First commit\n\nWith a body.")
        try await repo.branch("feature/sharp")
        try repo.write("code.swift", (1...40).map { "let value\($0) = \($0 * 2)" }.joined(separator: "\n") + "\n")
        try repo.write("folder/inner.txt", "inner\n")
        for index in 1...40 { try repo.write("evals/site/file\(index).mjs", "export default \(index)\n") }
        try await repo.commit("Second commit")
        try await repo.git("tag", "v1.0")
        return repo
    }

    static let profile = GitProfile(
        displayName: "Work Account", colorIndex: 1, author: GitIdentity(name: "Ada", email: "ada@example.invalid"))

    @Test func newTabPageIsSharp() async throws {
        let sandbox = try GitSandbox()
        let stage = try Stage(sandbox)
        defer { stage.controller.close() }
        await stage.audit("new-tab")
    }

    @Test func graphAndInspectorAreSharp() async throws {
        let sandbox = try GitSandbox()
        let repo = try await Self.repository(sandbox)
        let stage = try Stage(sandbox)
        defer { stage.controller.close() }
        let workbench = try await stage.open(repo)
        await Self.settled { !workbench.inspectorModel.files.isEmpty }
        await stage.audit("graph")
        workbench.inspectorModel.showsTree = true
        await stage.audit("graph-tree", levels: [.percent125])
        workbench.operations.showReflog()
        await stage.audit("reflog")
    }

    /// Moving a view onto the pixel grid must not change the place it is moved from. The system gave the centered switch
    /// of the file list one pixel more width on the grid than off it, so at 125 % it was moved back and forth forever.
    @Test(arguments: [510.4, 512.5, 514.3]) func theInspectorComesToRest(at width: Double) async throws {
        let sandbox = try GitSandbox()
        let repo = try await Self.repository(sandbox)
        for level in PreferencesStore.ZoomLevel.allCases {
            let stage = try Stage(sandbox, size: NSSize(width: 1180, height: 760))
            defer { stage.controller.close() }
            stage.model.preferences.zoomLevel = level
            stage.model.layout.sidebarWidth = 248
            stage.model.layout.inspectorWidth = width
            let workbench = try await stage.open(repo)
            await Self.settled { !workbench.inspectorModel.files.isEmpty }
            await ClosedTabDeallocatesTests.spin(200)
            #expect(await stage.comesToRest(), "\(level) is laid out without end")
        }
    }

    /// Aligning a list must end: a list at its very end, or one that is put back, is not aligned over and over.
    @Test func aligningScrolledListsStops() async throws {
        let sandbox = try GitSandbox()
        let repo = try await Self.repository(sandbox)
        let stage = try Stage(sandbox)
        defer { stage.controller.close() }
        let workbench = try await stage.open(repo)
        await Self.settled { !workbench.inspectorModel.files.isEmpty }
        for level in [PreferencesStore.ZoomLevel.percent75, .percent110, .percent125] {
            stage.model.preferences.zoomLevel = level
            await ClosedTabDeallocatesTests.spin(400)
            SharpnessAudit.scrollABit(in: stage.window)
            await ClosedTabDeallocatesTests.spin(400)
            SharpnessAudit.scrollToEnd(in: stage.window)
            await ClosedTabDeallocatesTests.spin(400)
            let count = stage.viewport.aligner.alignments
            #expect(count > 0)
            await ClosedTabDeallocatesTests.spin(600)
            #expect(stage.viewport.aligner.alignments == count, "still aligning at \(level)")
        }
    }

    /// A list that something puts back between two pixels is aligned again, but not for ever.
    @Test func aListThatIsPutBackIsSharp() async throws {
        let sandbox = try GitSandbox()
        let repo = try await Self.repository(sandbox)
        let stage = try Stage(sandbox)
        defer { stage.controller.close() }
        let workbench = try await stage.open(repo)
        await Self.settled { !workbench.inspectorModel.files.isEmpty }
        stage.model.preferences.zoomLevel = .percent90
        await ClosedTabDeallocatesTests.spin(400)
        let clip = try #require(workbench.graph?.tableView.enclosingScrollView?.contentView)
        SharpnessAudit.scrollABit(in: stage.window)
        let between = clip.bounds.origin
        await ClosedTabDeallocatesTests.spin(400)
        #expect(clip.bounds.origin != between)
        clip.scroll(to: between)
        await ClosedTabDeallocatesTests.spin(400)
        let soft = SharpnessAudit.softLayers(in: stage.window).soft
        #expect(soft.isEmpty, "\(soft.prefix(3).map(\.description))")

        let count = stage.viewport.aligner.alignments
        let observer = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
        ) { _ in
            MainActor.assumeIsolated { if clip.bounds.origin != between { clip.scroll(to: between) } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        clip.scroll(to: between)
        await ClosedTabDeallocatesTests.spin(1500)
        #expect(stage.viewport.aligner.alignments <= count + 3, "still taking turns")
    }

    /// Background work that keeps every thread of the shared pool busy must not hold up what is seen.
    @Test func aListIsAlignedInTimeWhileBackgroundWorkIsBusy() async throws {
        let sandbox = try GitSandbox()
        let repo = try await Self.repository(sandbox)
        let stage = try Stage(sandbox)
        defer { stage.controller.close() }
        let workbench = try await stage.open(repo)
        await Self.settled { !workbench.inspectorModel.files.isEmpty }
        stage.model.preferences.zoomLevel = .percent90
        await ClosedTabDeallocatesTests.spin(400)
        let clip = try #require(workbench.graph?.tableView.enclosingScrollView?.contentView)
        let work = [TaskPriority.high, .medium].flatMap { priority in
            (0..<ProcessInfo.processInfo.activeProcessorCount * 2).map { _ in
                Task.detached(priority: priority) { _ = usleep(400_000) }
            }
        }
        SharpnessAudit.scrollABit(in: stage.window)
        let between = clip.bounds.origin
        // Not `Task.sleep`, which waits for a thread of the pool as well.
        await withCheckedContinuation { done in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { done.resume() }
        }
        #expect(clip.bounds.origin != between)
        for task in work { await task.value }
    }

    /// SwiftUI on macOS 26 can leave a row where the previous zoom level put it.
    @Test func rowsLeftBetweenPixelsAreAlignedAfterAZoomChange() async throws {
        let sandbox = try GitSandbox()
        let repo = try await Self.repository(sandbox)
        try repo.write("code.swift", "let changed = true\n")
        try repo.write("untracked.txt", "new\n")
        let stage = try Stage(sandbox)
        defer { stage.controller.close() }
        let workbench = try await stage.open(repo)
        let graph = try #require(workbench.graph)
        await Self.settled { graph.selectWorkingDirectory() }
        let changes = try #require(workbench.inspectorModel.workingDirectory)
        await Self.settled { !changes.list.unstaged.isEmpty }
        await ClosedTabDeallocatesTests.spin(400)
        func rows(_ view: NSView) -> [NSTableRowView] {
            guard let table = view as? NSTableView, !(table is NavigatorOutlineView), !(table is GraphTableView) else {
                return view.subviews.flatMap(rows)
            }
            var found: [NSTableRowView] = []
            table.enumerateAvailableRowViews { row, _ in found.append(row) }
            return found
        }
        let content = try #require(stage.window.contentView)
        let row = try #require(rows(content).last)
        row.setFrameOrigin(NSPoint(x: row.frame.minX, y: row.frame.minY + 0.444))
        stage.viewport.aligner.alignAll()
        await ClosedTabDeallocatesTests.spin(300)
        let superview = try #require(row.superview)
        #expect(abs(row.frame.minY - superview.pixelAligned(row.frame).minY) < 0.001)
    }

    @Test func changesComposerAndDiffAreSharp() async throws {
        let sandbox = try GitSandbox()
        let repo = try await Self.repository(sandbox)
        try repo.write("code.swift", "let changed = true\n")
        try repo.write("notes.md", "# Notes\n\nChanged *text*.\n\n- one\n\n| a | b |\n|---|---|\n| 1 | 2 |\n")
        try repo.write("folder/inner.txt", "staged\n")
        try await repo.git("add", "folder/inner.txt")
        try repo.write("untracked.txt", "new\n")
        let stage = try Stage(sandbox)
        defer { stage.controller.close() }
        let workbench = try await stage.open(repo)
        let graph = try #require(workbench.graph)
        await Self.settled { graph.selectWorkingDirectory() }
        let changes = try #require(workbench.inspectorModel.workingDirectory)
        await Self.settled { !changes.list.unstaged.isEmpty && !changes.list.staged.isEmpty }
        await stage.audit("changes")
        changes.showsTree = true
        await stage.audit("changes-tree", levels: [.percent125])
        let diff = try #require(workbench.inspectorModel.diff)
        for (path, layout) in [("code.swift", DiffLayout.unified), ("code.swift", .split), ("code.swift", .fullFile)] {
            diff.layout = layout
            diff.open(.unstaged(path: path))
            await Self.settled { if case .loaded = diff.state { true } else { false } }
            await stage.audit("diff-\(layout)")
        }
        diff.open(.unstaged(path: "notes.md"))
        await Self.settled { if case .loaded = diff.state { true } else { false } }
        diff.toggleMarkdownPreview()
        await stage.audit("markdown", levels: [.percent80, .percent125, .percent150])
        stage.model.profiles.create(Self.profile, activate: true)
        await stage.audit("changes-with-profile")
    }

    @Test func blameRebaseAndConflictsAreSharp() async throws {
        let sandbox = try GitSandbox()
        let repo = try await Self.repository(sandbox)
        try await repo.git("switch", "-c", "other", "feature/sharp")
        try repo.write("code.swift", "let other = 1\n")
        try await repo.commit("Conflicting commit")
        try await repo.git("switch", "main")
        let stage = try Stage(sandbox)
        defer { stage.controller.close() }
        stage.model.profiles.create(Self.profile, activate: true)
        let workbench = try await stage.open(repo)
        await Self.settled { !workbench.inspectorModel.files.isEmpty }
        workbench.inspectorModel.openBlame("code.swift", nil)
        await stage.audit("blame")
        let operations = workbench.operations
        operations.prepareInteractiveRebase(after: try await repo.git("rev-parse", "feature/sharp"))
        await Self.settled { operations.interactiveRebase != nil }
        await stage.audit("rebase")
        operations.interactiveRebase = nil
        workbench.blameModel.close()
        _ = try? await repo.git("merge", "other")
        stage.controller.refreshRepository(nil)
        await Self.settled { operations.session.operationState != .clean }
        await stage.audit("merge-in-progress")
        operations.openNextConflict()
        await Self.settled { operations.resolver?.entry != nil }
        await stage.audit("resolver")
    }

    @Test func sheetsAndPopoversAreSharp() async throws {
        let sandbox = try GitSandbox()
        let repo = try await Self.repository(sandbox)
        let stage = try Stage(sandbox)
        defer { stage.controller.close() }
        stage.model.profiles.create(Self.profile, activate: true)
        let workbench = try await stage.open(repo)
        let operations = workbench.operations
        for (name, sheet) in [
            ("sheet-branch", OperationSheet.newBranch(start: "HEAD", label: "main")),
            ("sheet-stash", .stashCreate(paths: [])),
        ] {
            stage.model.preferences.zoomLevel = .percent125
            operations.sheet = sheet
            await Self.settled { !stage.window.sheets.isEmpty }
            await stage.audit(name, levels: [.percent125, .percent75, .percent150])
            operations.cancelSheet()
            await Self.settled { stage.window.sheets.isEmpty }
        }
    }

    /// A label with room for its whole text shows it whole, wherever it lands between the pixels.
    static let someLevels: [PreferencesStore.ZoomLevel] = [.percent75, .percent110, .percent125]

    @Test func graphSearchComparisonAndMessagesAreSharp() async throws {
        let sandbox = try GitSandbox()
        let repo = try await Self.repository(sandbox)
        let stage = try Stage(sandbox)
        defer { stage.controller.close() }
        stage.model.recents.noteOpened(path: repo.path, name: "sharpness", branch: "main")
        stage.model.recents.noteOpened(path: "/nowhere/missing", name: "missing", branch: nil)
        await stage.audit("new-tab-recents", levels: Self.someLevels)
        let workbench = try await stage.open(repo)
        let graph = try #require(workbench.graph)
        await Self.settled { !workbench.inspectorModel.files.isEmpty }
        graph.viewModel.searchText = "commit"
        graph.searchTextChanged()
        await Self.settled { !graph.viewModel.matches.isEmpty }
        workbench.operations.showToast(title: "Fetched", message: "2 new commits from a remote")
        await ClosedTabDeallocatesTests.spin(900)  // it slides in
        await stage.audit("graph-search-toast", levels: Self.someLevels)
        workbench.operations.showToast(title: "Push failed", message: "The remote refused it.", failed: true)
        graph.viewModel.searchText = ""
        graph.searchTextChanged()
        graph.showFileHistory(path: "code.swift", isDirectory: false)
        await ClosedTabDeallocatesTests.spin(900)
        await stage.audit("file-history", levels: Self.someLevels)
        stage.model.toast = nil
        let newer = try #require(ObjectID(hex: try await repo.git("rev-parse", "main")))
        let older = try #require(ObjectID(hex: try await repo.git("rev-parse", "main~1")))
        workbench.inspectorModel.show(selection: [older, newer], wip: false)
        await stage.audit("comparison", levels: Self.someLevels)
    }

    @Test func lineSelectionAndConflictListAreSharp() async throws {
        let sandbox = try GitSandbox()
        let repo = try await Self.repository(sandbox)
        try await repo.git("switch", "-c", "other", "feature/sharp")
        try repo.write("code.swift", "let other = 1\n")
        try await repo.commit("Conflicting commit")
        try await repo.git("switch", "main")
        try repo.write("notes.md", "# Notes\n\nChanged\n")
        let stage = try Stage(sandbox)
        defer { stage.controller.close() }
        let workbench = try await stage.open(repo)
        let graph = try #require(workbench.graph)
        await Self.settled { graph.selectWorkingDirectory() }
        let diff = try #require(workbench.inspectorModel.diff)
        diff.layout = .unified
        diff.open(.unstaged(path: "notes.md"))
        await Self.settled { if case .loaded = diff.state { true } else { false } }
        diff.click(row: 0, column: 0, modifiers: [])
        #expect(!diff.selection.isEmpty)
        await stage.audit("diff-line-selection", levels: Self.someLevels)
        diff.close()
        _ = try? await repo.git("merge", "other")
        stage.controller.refreshRepository(nil)
        await Self.settled { workbench.operations.session.operationState != .clean }
        let changes = try #require(workbench.inspectorModel.workingDirectory)
        await Self.settled { !changes.list.conflicts.isEmpty }
        await stage.audit("conflict-list", levels: Self.someLevels)
    }

    /// Small, odd and very wide windows, where positions fall on other fractions of a pixel; and light mode.
    @Test(arguments: [
        NSSize(width: 961, height: 641), NSSize(width: 1333, height: 777), NSSize(width: 3440, height: 1377),
    ])
    func everyWindowSizeIsSharp(_ size: NSSize) async throws {
        let sandbox = try GitSandbox()
        let repo = try await Self.repository(sandbox)
        try repo.write("code.swift", "let changed = true\n")
        let stage = try Stage(sandbox, size: size)
        defer { stage.controller.close() }
        stage.window.appearance = NSAppearance(named: .aqua)
        let workbench = try await stage.open(repo)
        let graph = try #require(workbench.graph)
        await Self.settled { graph.selectWorkingDirectory() }
        let diff = try #require(workbench.inspectorModel.diff)
        await stage.audit("size-\(Int(size.width))-changes", levels: Self.someLevels)
        diff.open(.unstaged(path: "code.swift"))
        await Self.settled { if case .loaded = diff.state { true } else { false } }
        await stage.audit("size-\(Int(size.width))-diff", levels: Self.someLevels)
        #expect(abs(stage.window.frame.width - size.width) < 1, "The display limited the window's size")
    }

    enum Container: CaseIterable { case none, list, insetList }

    @Test(arguments: Container.allCases) func zoomedLabelsKeepTheirWholeText(in container: Container) async throws {
        _ = NSApplication.shared
        let words = ["main", "notes.md", "Unstage All", "0/72", "untracked.txt", "Stage File", "Summary", "Staged (3)"]
        let columnWidth: CGFloat = 110
        let rows = 14
        func line(_ row: Int) -> some View {
            ZStack(alignment: .topLeading) {
                ForEach(Array(words.enumerated()), id: \.offset) { column, word in
                    Text(word).lineLimit(1).scaledFont(.system(size: 12))
                        .padding(.leading, CGFloat(column) * columnWidth + CGFloat(row) * 0.2)
                }
            }
        }
        let content = Group {
            if container == .none {
                ZStack(alignment: .topLeading) {
                    ForEach(0..<rows, id: \.self) { line($0).padding(.top, CGFloat($0) * 24.2) }
                }
            } else {
                List {
                    ForEach(0..<rows, id: \.self) { row in
                        line(row).zoomedListRow().listRowSeparator(.hidden)
                            .listRowInsets(
                                container == .list
                                    ? nil : EdgeInsets(top: 0, leading: Space.s4, bottom: 0, trailing: Space.s4))
                    }
                }
                .listStyle(.plain)
            }
        }
        .frame(width: 900, height: 400, alignment: .topLeading)
        for level in PreferencesStore.ZoomLevel.allCases {
            let zoom = CGFloat(level.factor)
            let host = WorkspaceHostingView(rootView: content)
            host.sizingOptions = []
            host.frame = NSRect(x: 0, y: 0, width: 900, height: 400)
            let canvas = NSView(frame: NSRect(x: 0, y: 0, width: 960, height: 600))
            canvas.addSubview(host)
            let viewport = WorkspaceZoomView()
            viewport.documentView = canvas
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1500, height: 1000), styleMask: [.borderless],
                backing: .buffered, defer: false)
            window.contentView = viewport
            window.alphaValue = 0
            window.orderBack(nil)
            defer { window.orderOut(nil) }
            viewport.setZoom(zoom)
            window.layoutIfNeeded()
            await ClosedTabDeallocatesTests.spin(200)
            let root = try #require(viewport.layer)
            var drawn: [Int: [CGFloat]] = [:]
            func visit(_ layer: CALayer) {
                // Not text: a scroll bar.
                if layer.delegate is NSScroller { return }
                let rect = layer.convert(layer.bounds, to: root)
                // Row backgrounds and separators span the list.
                if layer.contents != nil, rect.width > 4, rect.width < 200 {
                    drawn[Int((rect.minX / zoom + 5) / columnWidth), default: []].append(rect.width)
                }
                for child in layer.sublayers ?? [] { visit(child) }
            }
            visit(root)
            for (column, word) in words.enumerated() {
                let label = NSHostingView(rootView: Text(word).font(.system(size: 12).scaled(by: zoom)))
                let whole = label.fittingSize.width
                let widths = try #require(drawn[column], "\(word) was not drawn at \(level)")
                #expect(widths.count >= rows, "\(word) at \(level)")
                let cut = widths.filter { $0 < whole - 0.6 }
                #expect(cut.isEmpty, "\(word) at \(level): \(cut.count) of \(widths.count) truncated")
            }
        }
    }
}
