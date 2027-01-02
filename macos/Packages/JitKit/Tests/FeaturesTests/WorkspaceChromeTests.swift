import AppKit
import DesignSystem
import GitCore
import GitTestKit
import Services
import SwiftUI
import Testing

@testable import Features

/// The window's chrome does not take part in the workspace zoom: the toolbar looks the same at every level, and
/// the zoomed panes start right below it, with no space lost on any side.
@MainActor @Suite(.serialized) struct WorkspaceChromeTests {
    /// What the panes and the toolbar measure, in window points from the top left corner.
    struct Geometry {
        var actionBar = NSRect.zero
        var inspector = NSRect.zero
        var branchHeader = NSRect.zero
        var panes = NSRect.zero
        /// macOS 26 floats the sidebar 8 points inside its column; macOS 27 does not.
        var sidebarInset: CGFloat = 0
        var toolbarBottom: CGFloat = 0

        @MainActor init(_ stage: SharpnessTests.Stage, _ workbench: WorkbenchController) throws {
            let height = stage.window.frame.height
            func rect(_ view: NSView) -> NSRect {
                let rect = view.convert(view.bounds, to: nil)
                return NSRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
            }
            func host<V: View>(_ type: V.Type, in root: NSView) throws -> NSView {
                try #require(WorkspaceChromeTests.first(WorkspaceHostingView<V>.self, in: root))
            }
            actionBar = rect(try host(GraphBar.self, in: workbench.view))
            inspector = rect(try host(CommitInspectorView.self, in: workbench.view))
            branchHeader = rect(try host(SidebarBranchHeader.self, in: workbench.view))
            panes = workbench.splitViewItems.map { rect($0.viewController.view) }.reduce(NSRect.null) { $0.union($1) }
            sidebarInset = rect(workbench.splitViewItems[0].viewController.view).minX
            toolbarBottom = height - stage.window.contentLayoutRect.maxY
        }

        func distance(to other: Geometry) -> CGFloat {
            var largest: CGFloat = 0
            for (mine, theirs) in zip(rects, other.rects) {
                let edges: [CGFloat] = [
                    mine.minX - theirs.minX, mine.minY - theirs.minY, mine.maxX - theirs.maxX, mine.maxY - theirs.maxY,
                ]
                for edge in edges { largest = max(largest, abs(edge)) }
            }
            return largest
        }

        private var rects: [NSRect] { [actionBar, inspector, branchHeader, panes] }
    }

    static func first<V: NSView>(_ type: V.Type, in view: NSView) -> V? {
        (view as? V) ?? view.subviews.lazy.compactMap { first(type, in: $0) }.first
    }

    func stage(_ sandbox: GitSandbox, size: NSSize, commits: Int = 1, change: String? = nil) async throws
        -> (SharpnessTests.Stage, WorkbenchController)
    {
        let repo = try await sandbox.makeRepository()
        for number in 1..<commits { try await repo.git("commit", "-q", "--allow-empty", "-m", "Commit \(number)") }
        try repo.write("file.swift", "let value = 1\n")
        try await repo.commit("Commit")
        if let change { try repo.write("file.swift", change) }
        let stage = try SharpnessTests.Stage(sandbox, size: size)
        // With a mouse attached the system's scroll bars take room; without one they float.
        stage.viewport.scrollerStyle = .legacy
        let workbench = try await stage.open(repo)
        await SharpnessTests.settled { !workbench.inspectorModel.files.isEmpty && !workbench.isInspectorCollapsed }
        return (stage, workbench)
    }

    private static let upAndDown = PreferencesStore.ZoomLevel.allCases + PreferencesStore.ZoomLevel.allCases.reversed()

    func zoom(_ stage: SharpnessTests.Stage, to level: PreferencesStore.ZoomLevel) async {
        stage.model.preferences.zoomLevel = level
        await SharpnessTests.settled { abs(stage.viewport.zoomFactor - level.factor) < 0.001 }
        stage.window.layoutIfNeeded()
        await ClosedTabDeallocatesTests.spin(80)
        stage.window.layoutIfNeeded()
    }

    /// The lower window is too low for the workspace at a high zoom, which then scrolls.
    @Test(arguments: [920, 674])
    func panesFillTheWindowBelowTheToolbarAtEveryZoom(height: CGFloat) async throws {
        let (stage, workbench) = try await stage(try GitSandbox(), size: NSSize(width: 1500, height: height))
        defer { stage.controller.close() }
        for level in Self.upAndDown {
            await zoom(stage, to: level)
            let shown = try Geometry(stage, workbench)
            let name = "\(Int(level.factor * 100)) %"
            let inset = shown.sidebarInset
            #expect(inset < 8.6 * level.factor, "\(name): the sidebar starts at \(inset)")
            #expect(abs(shown.actionBar.minY - shown.toolbarBottom) < 0.6, "\(name): action bar at \(shown.actionBar)")
            #expect(abs(shown.inspector.minY - shown.toolbarBottom) < 0.6, "\(name): inspector at \(shown.inspector)")
            #expect(
                abs(shown.branchHeader.minY - shown.toolbarBottom - inset - Space.s3 * level.factor) < 1.1,
                "\(name): sidebar content at \(shown.branchHeader)")
            let window = stage.window.frame.size
            let isScrolled = stage.viewport.hasVerticalScroller
            #expect(isScrolled == (shown.panes.maxY > window.height + 0.6), "\(name)")
            let edge = window.width - (isScrolled ? stage.viewport.verticalScroller?.frame.width ?? 0 : 0)
            #expect(
                abs(shown.panes.minX - inset) < 0.6 && abs(shown.panes.minY - shown.toolbarBottom) < 0.6
                    && abs(shown.panes.maxX - edge) < 0.6 && shown.panes.maxY > window.height - 0.6,
                "\(name): the panes cover \(shown.panes) of \(window)")
        }
    }

    /// Zooming puts every pane in place at once: nothing moves again afterwards.
    @Test func nothingMovesAfterAZoomChange() async throws {
        let (stage, workbench) = try await stage(try GitSandbox(), size: NSSize(width: 1500, height: 920))
        defer { stage.controller.close() }
        for level in Self.upAndDown {
            stage.model.preferences.zoomLevel = level
            await SharpnessTests.settled { abs(stage.viewport.zoomFactor - level.factor) < 0.001 }
            stage.window.layoutIfNeeded()
            let first = try Geometry(stage, workbench)
            await ClosedTabDeallocatesTests.spin(250)
            stage.window.layoutIfNeeded()
            let moved = try Geometry(stage, workbench).distance(to: first)
            #expect(moved < 0.6, "\(Int(level.factor * 100)) %: moved by \(moved) points")
        }
    }

    /// Every layer that shows something and every system control: where it is, and what size its picture or text has.
    private func look(of stage: SharpnessTests.Stage) throws -> [String] {
        let content = try #require(stage.window.contentView)
        let root = try #require(content.layer)
        func short(_ rect: NSRect) -> String {
            [rect.minX, rect.minY, rect.width, rect.height]
                .map { String(format: "%.1f", ($0 * 10).rounded() / 10 + 0.0) }.joined(separator: " ")
        }
        var lines: [String] = []
        func visit(_ layer: CALayer) {
            guard !layer.isHidden, layer.opacity > 0 else { return }
            // AppKit draws a view in parts; how far those reach beyond the view is its own business.
            let name = "\(type(of: layer))"
            if layer.contents != nil, layer.bounds.width > 0, name != "ContentLayer" {
                lines.append("\(name) \(short(layer.convert(layer.bounds, to: root)))")
            }
            layer.sublayers?.forEach(visit)
        }
        visit(root)
        func visit(_ view: NSView) {
            guard !view.isHidden else { return }
            if let control = view as? NSControl, !(control is NSScroller), let font = control.font {
                let size = String(format: "%.2f", font.pointSize)
                let frame = short(view.convert(view.bounds, to: content))
                lines.append("\(type(of: view)) \"\(control.stringValue)\" font \(size) \(frame)")
            }
            view.subviews.forEach(visit)
        }
        visit(content)
        return lines
    }

    /// A level looks the same whether one zoomed in or out to it. The second width falls between two pixels at most
    /// levels, like the default one does on macOS 26. The lower window scrolls at a high zoom, and the inspector's width
    /// there falls between two pixels at 125 %.
    @Test(
        arguments: [PanelMetrics.sidebarDefault, 253],
        [NSSize(width: 1500, height: 920), NSSize(width: 1492, height: 674)])
    func aLevelLooksTheSameFromBothSides(sidebar: CGFloat, size: NSSize) async throws {
        let (stage, workbench) = try await stage(try GitSandbox(), size: size, commits: 12)
        defer { stage.controller.close() }
        stage.model.layout.sidebarWidth = sidebar
        workbench.willBecomeVisible()
        var seen: [CGFloat: [String]] = [:]
        for level in Self.upAndDown {
            await zoom(stage, to: level)
            var look = [String]()
            // What stays counts: the system may still be moving its glass, like right after the window opened.
            for _ in 0..<10 {
                await ClosedTabDeallocatesTests.spin(200)
                let last = look
                look = try self.look(of: stage)
                if look == last { break }
            }
            guard let before = seen[level.factor] else {
                seen[level.factor] = look
                continue
            }
            let gone = before.filter { !look.contains($0) }
            let new = look.filter { !before.contains($0) }
            #expect(
                gone.isEmpty && new.isEmpty,
                """
                \(Int(level.factor * 100)) %, zooming in:
                \(gone.prefix(8).joined(separator: "\n"))
                zooming out:
                \(new.prefix(8).joined(separator: "\n"))
                """)
        }
    }

    /// The close button of a message answers the pointer: a surface appears behind it, and goes again.
    @Test func theMessagesCloseButtonShowsThePointer() async throws {
        let (stage, _) = try await stage(try GitSandbox(), size: NSSize(width: 1200, height: 800))
        defer {
            TestPointer.remove()
            stage.controller.close()
        }
        for level in [PreferencesStore.ZoomLevel.percent100, .percent125] {
            await zoom(stage, to: level)
            // Failed, so that it stays.
            stage.model.toast = OperationToast(title: "Fetch failed", message: "No connection.", failed: true)
            let content = try #require(stage.window.contentView)
            let host = try #require(Self.first(WorkspaceHostingView<OperationToasts>.self, in: content))
            await SharpnessTests.settled { host.frame.height > 40 }
            await ClosedTabDeallocatesTests.spin(500)  // It slides in.
            let hosting = try #require(host.subviews.first)
            // The button's box ends where the message's padding ends, less the part it reaches into it.
            let corner = Space.s5 - Space.s3 + 12
            let button = host.convert(NSPoint(x: host.bounds.maxX, y: 0), to: nil)
            let center = NSPoint(x: button.x - corner * level.factor, y: button.y - corner * level.factor)
            /// The brightness beside the cross, inside the button's box.
            func surface() throws -> CGFloat {
                let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                let point = hosting.convert(NSPoint(x: center.x - 9 * level.factor, y: center.y), from: nil)
                let pixels = CGFloat(rep.pixelsWide) / hosting.bounds.width
                let color = rep.colorAt(x: Int(point.x * pixels), y: Int(point.y * pixels))
                return try #require(color?.usingColorSpace(.sRGB)).brightnessComponent
            }
            func send(_ type: NSEvent.EventType, at point: NSPoint) throws {
                TestPointer.place(at: point, in: stage.window)
                let time = ProcessInfo.processInfo.systemUptime
                let number = stage.window.windowNumber
                if type == .mouseMoved {
                    let event = NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [], timestamp: time, windowNumber: number,
                        context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
                    hosting.mouseMoved(with: try #require(event))
                    return
                }
                // Looked up each time: SwiftUI replaces the area when it lays the message out.
                let area = try #require(
                    hosting.trackingAreas.first { $0.owner === hosting && $0.options.contains(.mouseMoved) })
                let event = try #require(
                    NSEvent.enterExitEvent(
                        with: type, location: point, modifierFlags: [], timestamp: time, windowNumber: number,
                        context: nil, eventNumber: 0,
                        trackingNumber: Int(bitPattern: Unmanaged.passUnretained(area).toOpaque()), userData: nil))
                hosting.mouseEntered(with: event)
            }
            let resting = try surface()
            // The surface fades in, later on a busy machine, so the event is sent again until it shows.
            var hovered = resting
            for _ in 0..<20 where abs(hovered - resting) <= 0.03 {
                try send(.mouseEntered, at: center)
                try send(.mouseMoved, at: center)
                await ClosedTabDeallocatesTests.spin(400)
                hovered = try surface()
            }
            withKnownIssue("The pointer of this Mac is hidden", isIntermittent: true) {
                #expect(abs(hovered - resting) > 0.03, "\(level): nothing shows that the pointer is over the button")
            } when: {
                TestPointer.isHidden
            }
            try send(.mouseMoved, at: NSPoint(x: center.x - 200, y: center.y))
            var left = try surface()
            for _ in 0..<30 where abs(left - resting) >= 0.01 {
                await ClosedTabDeallocatesTests.spin(100)
                left = try surface()
            }
            #expect(abs(left - resting) < 0.01, "\(level): the surface stays after the pointer left")
            stage.model.toast = nil
            await ClosedTabDeallocatesTests.spin(400)
        }
    }

    @Test func panelsReturnToTheirWidthsWhenThereIsRoomAgain() async throws {
        let (stage, workbench) = try await stage(try GitSandbox(), size: NSSize(width: 1300, height: 900))
        defer { stage.controller.close() }
        func widths() -> [CGFloat] {
            [workbench.sidebarWidth, workbench.splitViewItems.last?.viewController.view.frame.width ?? 0]
        }
        func expectChosen(_ when: String) {
            let shown = widths()
            #expect(abs(shown[0] - PanelMetrics.sidebarDefault) < 1.1, "\(when): sidebar \(shown[0])")
            #expect(abs(shown[1] - PanelMetrics.inspectorDefault) < 1.1, "\(when): inspector \(shown[1])")
        }
        await zoom(stage, to: .percent100)
        expectChosen("at first")
        await zoom(stage, to: .percent150)
        #expect(widths()[1] < PanelMetrics.inspectorDefault - 20, "this window must be too small for the chosen widths")
        await zoom(stage, to: .percent100)
        expectChosen("after zooming in and out")
        stage.window.setContentSize(NSSize(width: 960, height: 900))
        await zoom(stage, to: .percent100)
        #expect(widths()[1] < PanelMetrics.inspectorDefault - 20)
        stage.window.setContentSize(NSSize(width: 1300, height: 900))
        await zoom(stage, to: .percent100)
        expectChosen("after making the window smaller and larger")
        #expect(stage.model.layout.sidebarWidth == PanelMetrics.sidebarDefault)
        #expect(stage.model.layout.inspectorWidth == PanelMetrics.inspectorDefault)
    }

    @Test func theInspectorGivesWayBeforeTheSidebar() {
        func fitted(_ sidebar: CGFloat?, _ inspector: CGFloat?, _ available: CGFloat) -> [CGFloat] {
            let widths = LayoutState.fitted(sidebar: sidebar, inspector: inspector, available: available)
            return [widths.sidebar, widths.inspector]
        }
        #expect(fitted(260, 420, 1200) == [260, 420])
        #expect(fitted(260, 420, 1000) == [260, 380])
        #expect(fitted(260, 420, 920) == [220, 340])
        #expect(fitted(260, 420, 700) == [200, 340])
        #expect(fitted(nil, 420, 780) == [0, 420])
        #expect(fitted(380, nil, 700) == [340, 0])
    }

    /// The toolbar's items in window points, by identifier.
    private func toolbarItems(_ stage: SharpnessTests.Stage) throws -> [String: NSRect] {
        let toolbar = try #require(stage.window.toolbar)
        let shown = try #require(toolbar.visibleItems)
        var items: [String: NSRect] = [:]
        for item in shown {
            guard let view = item.view else { continue }
            items[item.itemIdentifier.rawValue] = view.convert(view.bounds, to: nil)
        }
        return items
    }

    /// In the lower window the workspace scrolls at a high zoom.
    @Test(arguments: [920, 674])
    func theToolbarLooksTheSameAtEveryZoom(height windowHeight: CGFloat) async throws {
        let (stage, workbench) = try await stage(try GitSandbox(), size: NSSize(width: 1500, height: windowHeight))
        defer { stage.controller.close() }
        stage.model.newTab()
        stage.model.select(try #require(stage.model.tabs.first).id)
        await SharpnessTests.settled { stage.controller.activeWorkbench != nil }
        await zoom(stage, to: .percent100)
        let height = stage.window.frame.height - stage.window.contentLayoutRect.maxY
        let first = try toolbarItems(stage)
        let toggle = MainWindowController.sidebarToggleIdentifier.rawValue
        let logotype = MainWindowController.logotypeIdentifier.rawValue
        let strip = MainWindowController.stripIdentifier.rawValue
        let bell = MainWindowController.updatesIdentifier.rawValue
        for level in Self.upAndDown + [.percent150, .percent75] {
            await zoom(stage, to: level)
            let name = "\(Int(level.factor * 100)) %"
            func sidebarEdge() -> CGFloat {
                workbench.view.convert(NSPoint(x: workbench.sidebarWidth, y: 0), to: nil).x
            }
            // The toolbar follows the sidebar when the system has laid it out, some turns of the run loop later.
            await SharpnessTests.settled {
                guard let logo = try? toolbarItems(stage)[logotype] else { return false }
                return logo.maxX < sidebarEdge() && sidebarEdge() - logo.maxX < 20
            }
            let items = try toolbarItems(stage)
            #expect(Set(items.keys) == [toggle, logotype, strip, bell], "\(name): \(items.keys)")
            #expect(items[toggle] == first[toggle], "\(name)")
            #expect(items[bell] == first[bell], "\(name)")
            #expect(stage.window.titlebarSeparatorStyle == .automatic)
            let sidebar = sidebarEdge()
            let logo = try #require(items[logotype])
            #expect(logo.size == first[logotype]?.size && logo.midY == first[logotype]?.midY, "\(name): \(logo)")
            #expect(logo.maxX < sidebar && sidebar - logo.maxX < 20, "\(name): logotype at \(logo), sidebar \(sidebar)")
            // The tabs start at the sidebar's edge and fill the toolbar from top to bottom.
            let tabs = try #require(items[strip])
            #expect(
                tabs.minX >= sidebar - 0.5 && tabs.minX - sidebar < 12, "\(name): tabs at \(tabs), sidebar \(sidebar)")
            #expect(
                abs(tabs.height - height) < 0.6 && abs(tabs.maxY - stage.window.frame.height) < 0.6, "\(name): \(tabs)")
            // They take all the room up to the items at the trailing end.
            #expect(abs(tabs.maxX - (first[strip]?.maxX ?? 0)) < 1.1, "\(name): tabs at \(tabs)")
        }
        // Without the sidebar they begin beside the logotype and take its room too.
        workbench.toggleSidebar(nil)
        await SharpnessTests.settled { workbench.isSidebarCollapsed }
        await ClosedTabDeallocatesTests.spin(600)
        let items = try toolbarItems(stage)
        let logo = try #require(items[logotype])
        let tabs = try #require(items[strip])
        #expect(tabs.minX - logo.maxX < 12, "tabs at \(tabs), logotype at \(logo)")
        #expect(abs(tabs.maxX - (first[strip]?.maxX ?? 0)) < 1.1, "tabs at \(tabs)")
    }

    static func all<V: NSView>(_ type: V.Type, in view: NSView) -> [V] {
        (view as? V).map { [$0] } ?? view.subviews.flatMap { all(type, in: $0) }
    }

    /// The system's own controls are drawn outside the zoom and have to follow it with their size and their font.
    @Test func systemControlsFollowTheZoom() async throws {
        let (stage, workbench, _) = try await openDiff(lines: 3)
        defer { stage.controller.close() }
        func shown<V: NSView>(_ type: V.Type) -> [V] {
            Self.all(type, in: workbench.view)
                .filter { !$0.isHiddenOrHasHiddenAncestor && $0.visibleRect.height > 0 }
                .sorted { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
        }
        func segments() -> [(height: CGFloat, font: CGFloat)] {
            shown(NSSegmentedControl.self).map { ($0.convert($0.bounds, to: nil).height, $0.font?.pointSize ?? 0) }
        }
        await zoom(stage, to: .percent100)
        let normal = segments()
        #expect(normal.count == 2, "the view's switch and the file list's: \(normal)")
        for level in Self.upAndDown {
            await zoom(stage, to: level)
            let name = "\(Int(level.factor * 100)) %"
            let zoomed = segments()
            #expect(zoomed.count == normal.count)
            for (control, wanted) in zip(zoomed, normal) {
                // The system has five sizes: the nearest one, never the one of another level.
                #expect(
                    abs(control.height - wanted.height * level.factor) <= 4,
                    "\(name): \(control.height) pt high, \(wanted.height) pt at 100 %")
                #expect(
                    abs(control.font - wanted.font * level.factor) < 0.01,
                    "\(name): labels of \(control.font) pt, \(wanted.font) pt at 100 %")
            }
            // The system draws the symbol of such a menu itself, at one size.
            #expect(shown(NSPopUpButton.self).isEmpty, "\(name): a menu that does not follow the zoom")
        }
    }

    /// A diff has scroll bars only where its lines do not fit, and its rows reach the pane's edge.
    @Test(arguments: [DiffLayout.unified, .split, .fullFile])
    func aDiffScrollsOnlyWhereItHasTo(layout: DiffLayout) async throws {
        for (lines, width) in [(3, 40), (400, 40), (3, 900), (400, 900)] {
            let (stage, workbench, diff) = try await openDiff(lines: lines, width: width)
            defer { stage.controller.close() }
            diff.layout = layout
            await SharpnessTests.settled { diff.source?.layout == layout }
            let code = try #require(
                Self.all(CodeLinesView.self, in: workbench.view).first { !$0.isHiddenOrHasHiddenAncestor })
            let scroll = try #require(code.enclosingScrollView)
            for level in PreferencesStore.ZoomLevel.allCases + [.percent75] {
                await zoom(stage, to: level)
                let name = "\(lines) lines of \(width), \(Int(level.factor * 100)) %"
                #expect(scroll.hasVerticalScroller == (lines > 100), "\(name): vertical bar")
                #expect(scroll.hasHorizontalScroller == (width > 100), "\(name): horizontal bar")
                #expect(
                    abs(code.frame.width - scroll.contentView.bounds.width) < 0.01 || width > 100,
                    "\(name): rows end at \(code.frame.width) of \(scroll.contentView.bounds.width)")
            }
        }
    }

    /// A window with the changes of one file open.
    func openDiff(lines: Int, width: Int = 40) async throws
        -> (SharpnessTests.Stage, WorkbenchController, DiffViewModel)
    {
        let sandbox = try GitSandbox()
        let line = String(repeating: "x", count: width) + "\n"
        let (stage, workbench) = try await stage(
            sandbox, size: NSSize(width: 1900, height: 1000), change: String(repeating: line, count: lines))
        let graph = try #require(workbench.graph)
        await SharpnessTests.settled { graph.selectWorkingDirectory() }
        let diff = try #require(workbench.inspectorModel.diff)
        diff.open(.unstaged(path: "file.swift"))
        await SharpnessTests.settled { if case .loaded = diff.state { true } else { false } }
        return (stage, workbench, diff)
    }

    /// The logotype and the tabs stay where they are when a New Tab is opened, at the default sidebar width and
    /// at one the user chose.
    @Test func aNewTabKeepsTheToolbarInPlace() async throws {
        let (stage, workbench) = try await stage(try GitSandbox(), size: NSSize(width: 1900, height: 1000))
        defer { stage.controller.close() }
        let repository = try #require(stage.model.tabs.first).id
        stage.model.newTab()
        let page = try #require(stage.model.activeTabID)
        for sidebar in [PanelMetrics.sidebarDefault, PanelMetrics.sidebarDefault + 60] {
            for level in PreferencesStore.ZoomLevel.allCases {
                stage.model.select(repository)
                await SharpnessTests.settled { stage.controller.activeWorkbench === workbench }
                stage.model.layout.sidebarWidth = sidebar
                workbench.willBecomeVisible()
                await zoom(stage, to: level)
                let there = try toolbarItems(stage)
                stage.model.select(page)
                await zoom(stage, to: level)
                let name = "sidebar \(sidebar), \(Int(level.factor * 100)) %"
                #expect(stage.controller.activeWorkbench == nil, "\(name)")
                let here = try toolbarItems(stage)
                #expect(here == there, "\(name): \(here), in the repository \(there)")
            }
        }
    }

    /// In a window that is too low for the workspace, the divider is as high at 125 % as at 150 %. Nothing changes inside
    /// the split view then, which is all the toolbar listens to.
    @Test func aNewTabsToolbarFollowsTheZoomInALowWindow() async throws {
        let (stage, _) = try await stage(try GitSandbox(), size: NSSize(width: 1500, height: 674))
        defer { stage.controller.close() }
        stage.model.newTab()
        await SharpnessTests.settled { stage.controller.activeWorkbench == nil }
        await zoom(stage, to: .percent100)
        await zoom(stage, to: .percent125)
        let before = try toolbarItems(stage)
        await zoom(stage, to: .percent150)
        #expect(try toolbarItems(stage) != before)
        await zoom(stage, to: .percent125)
        await ClosedTabDeallocatesTests.spin(200)
        let after = try toolbarItems(stage)
        #expect(after == before, "\(after), before \(before)")
    }

    /// The tab strip never falls into the toolbar's overflow menu, whatever stands beside it.
    @Test func everyToolbarItemStaysVisible() async throws {
        let (stage, workbench) = try await stage(try GitSandbox(), size: NSSize(width: 1500, height: 920))
        defer { stage.controller.close() }
        for _ in 0..<9 { stage.model.newTab() }
        stage.model.select(try #require(stage.model.tabs.first).id)
        await SharpnessTests.settled { stage.controller.activeWorkbench === workbench }
        for sidebar in [PanelMetrics.sidebarMin, PanelMetrics.sidebarMax] {
            stage.model.layout.sidebarWidth = sidebar
            for width: CGFloat in [960, 1500] {
                stage.window.setContentSize(NSSize(width: width, height: 800))
                for level in PreferencesStore.ZoomLevel.allCases {
                    await zoom(stage, to: level)
                    let name = "sidebar \(sidebar), window \(width), \(Int(level.factor * 100)) %"
                    let toolbar = try #require(stage.window.toolbar)
                    let missing = toolbar.items.filter { item in
                        item.view != nil && !(toolbar.visibleItems ?? []).contains { $0 === item }
                    }
                    #expect(missing.isEmpty, "\(name): \(missing.map(\.itemIdentifier.rawValue))")
                    let bell = try #require(try toolbarItems(stage)[MainWindowController.updatesIdentifier.rawValue])
                    #expect(
                        bell.maxX <= stage.window.frame.width && bell.maxX > stage.window.frame.width - 30, "\(name)")
                }
            }
        }
    }

    /// Without room for titles the action bar keeps its height, so the rows below it stay where they are.
    @Test func theActionBarKeepsItsHeightWithoutTitles() async throws {
        let (stage, workbench) = try await stage(try GitSandbox(), size: NSSize(width: 1500, height: 920))
        defer { stage.controller.close() }
        await zoom(stage, to: .percent100)
        let titled = try Geometry(stage, workbench).actionBar
        stage.window.setContentSize(NSSize(width: 960, height: 920))
        await zoom(stage, to: .percent100)
        let narrow = try Geometry(stage, workbench).actionBar
        #expect(narrow.width < 400)
        #expect(abs(narrow.height - titled.height) < 0.6, "\(titled.height) became \(narrow.height)")
    }

    /// The table rounds its columns to device pixels when the zoom changes. That is layout, not a width the user chose:
    /// chosen widths are saved and never narrow, so the history would no longer fit.
    @Test func zoomingNeverChoosesColumnWidths() async throws {
        let (stage, workbench) = try await stage(try GitSandbox(), size: NSSize(width: 1300, height: 800))
        defer { stage.controller.close() }
        let graph = try #require(stage.controller.activeGraph)
        let table = graph.tableView
        for level in Self.upAndDown {
            await zoom(stage, to: level)
            let name = "\(Int(level.factor * 100)) %"
            #expect(workbench.tab.ui[GraphViewController.columnsKey] == nil, "\(name)")
            #expect(stage.model.preferences.graphColumns == nil, "\(name)")
            let columns = table.tableColumns.filter { !$0.isHidden }.reduce(0) { $0 + $1.width }
            let room = try #require(table.enclosingScrollView).contentView.bounds.width
            #expect(columns <= room + 0.5, "\(name): the columns take \(columns) of \(room) points")
        }
    }

    /// The history's scroll bar appears after the columns got their widths: they make room for it, or their end
    /// (the author, the time tags) hides behind it and a second bar shows up.
    @Test func theHistoryFitsBesideItsScrollBar() async throws {
        let (stage, _) = try await stage(try GitSandbox(), size: NSSize(width: 1300, height: 700), commits: 30)
        defer { stage.controller.close() }
        let graph = try #require(stage.controller.activeGraph)
        let scroll = try #require(graph.tableView.enclosingScrollView)
        scroll.scrollerStyle = .legacy
        await SharpnessTests.settled { graph.loadedCount == 30 }
        for level in Self.upAndDown {
            await zoom(stage, to: level)
            let name = "\(Int(level.factor * 100)) %"
            #expect(scroll.verticalScroller?.isHidden == false, "\(name)")
            #expect(scroll.horizontalScroller?.isHidden != false, "\(name)")
            let columns = graph.tableView.tableColumns.filter { !$0.isHidden }.reduce(0) { $0 + $1.width }
            #expect(
                columns <= scroll.contentView.bounds.width + 0.5,
                "\(name): the columns take \(columns) of \(scroll.contentView.bounds.width) points")
        }
    }

    /// Every cell covers its row, no pixel more or less: otherwise the line between two commits has a break at each row's
    /// edge, and the rows look unevenly spaced.
    @Test func historyCellsCoverTheirRows() async throws {
        let (stage, _) = try await stage(try GitSandbox(), size: NSSize(width: 1300, height: 700), commits: 30)
        defer { stage.controller.close() }
        let graph = try #require(stage.controller.activeGraph)
        let table = graph.tableView
        await SharpnessTests.settled { graph.loadedCount == 30 }
        for level in Self.upAndDown {
            await zoom(stage, to: level)
            var off: [String] = []
            var cells = 0
            table.enumerateAvailableRowViews { rowView, row in
                for column in 0..<table.numberOfColumns {
                    guard let cell = rowView.view(atColumn: column) as? NSView, cell.frame.width > 0 else { continue }
                    cells += 1
                    if abs(cell.frame.minY) > 0.01 || abs(cell.frame.height - rowView.bounds.height) > 0.01 {
                        off.append("row \(row), column \(column): \(cell.frame) in \(rowView.bounds.height)")
                    }
                }
            }
            #expect(cells > 30)
            #expect(off.isEmpty, "\(Int(level.factor * 100)) %: \(off.count) of \(cells), \(off.first ?? "")")
        }
    }

    /// The first row stays right below the column titles: the room above it changes by a fraction with the zoom, and
    /// the list used to stay scrolled by that fraction, a pixel of its first row hidden.
    @Test func theHistoryStaysAtItsTop() async throws {
        let (stage, _) = try await stage(try GitSandbox(), size: NSSize(width: 1300, height: 700), commits: 30)
        defer { stage.controller.close() }
        let graph = try #require(stage.controller.activeGraph)
        let scroll = try #require(graph.tableView.enclosingScrollView)
        await SharpnessTests.settled { graph.loadedCount == 30 }
        for level in Self.upAndDown {
            await zoom(stage, to: level)
            let clip = scroll.contentView
            let hidden = clip.bounds.minY + clip.contentInsets.top
            #expect(abs(hidden) < 0.01, "\(Int(level.factor * 100)) %: \(hidden) points of the first row are hidden")
        }
        // Somewhere else in the list nothing pulls it back up.
        await zoom(stage, to: .percent100)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 120))
        scroll.reflectScrolledClipView(scroll.contentView)
        await zoom(stage, to: .percent110)
        #expect(abs(scroll.contentView.bounds.minY - 120) < 8, "\(scroll.contentView.bounds.minY)")
    }

    /// The age of a row ("7 hours ago") used to sit on whatever column came last, in a window of this size on the author's
    /// name. Both rows are by the same author, and only the first one shows its age.
    @Test func theAgeOfARowLeavesTheAuthorReadable() async throws {
        let (stage, _) = try await stage(try GitSandbox(), size: NSSize(width: 1180, height: 760), commits: 5)
        defer { stage.controller.close() }
        let graph = try #require(stage.controller.activeGraph)
        let table = graph.tableView
        await SharpnessTests.settled { graph.loadedCount == 5 }
        await zoom(stage, to: .percent100)
        table.deselectAll(nil)
        func author(_ row: Int) throws -> Data {
            let rowView = try #require(table.rowView(atRow: row, makeIfNecessary: true))
            let column = table.column(withIdentifier: GraphViewController.columnAuthor)
            let cell = try #require(rowView.view(atColumn: column) as? NSView)
            #expect(cell.frame.width >= GraphColumnLayout.Column.author.minWidth)
            // Without the line across the row's top edge.
            let area = NSRect(
                x: cell.frame.minX, y: 1, width: cell.frame.width, height: rowView.bounds.height - 1)
            let image = try #require(rowView.bitmapImageRepForCachingDisplay(in: area))
            rowView.cacheDisplay(in: area, to: image)
            return try #require(image.tiffRepresentation)
        }
        #expect(try author(2) == author(1), "two rows without an age differ: the comparison says nothing")
        #expect(try author(0) == author(1))
    }

    @Test func draggingAColumnTitlesEdgeChoosesItsWidth() async throws {
        let (stage, workbench) = try await stage(try GitSandbox(), size: NSSize(width: 1500, height: 920))
        defer { stage.controller.close() }
        let table = try #require(stage.controller.activeGraph).tableView
        let header = try #require(table.headerView)
        let author = try #require(table.tableColumn(withIdentifier: GraphViewController.columnAuthor))
        for (level, distance) in [
            (PreferencesStore.ZoomLevel.percent100, 40.0), (.percent125, -20.0), (.percent75, 60),
        ] {
            await zoom(stage, to: level)
            let before = author.width
            let edge = header.headerRect(ofColumn: table.column(withIdentifier: author.identifier))
            let start = header.convert(NSPoint(x: edge.maxX - 1, y: edge.midY), to: nil)
            func event(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
                try #require(
                    NSEvent.mouseEvent(
                        with: type, location: NSPoint(x: start.x + x * level.factor, y: start.y), modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: stage.window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            }
            header.mouseDown(with: try event(.leftMouseDown, 0))
            for step in [0.5, 1] { header.mouseDragged(with: try event(.leftMouseDragged, distance * step)) }
            header.mouseUp(with: try event(.leftMouseUp, distance))
            #expect(abs(author.width - before - distance) < 1.5, "\(before) became \(author.width)")
            let saved = GraphColumnLayout(json: workbench.tab.ui[GraphViewController.columnsKey])
            #expect(saved.widths[.author] == author.width)
            #expect(Set(saved.widths.keys) == [.author])
        }
    }
}

/// A pointer for one window. SwiftUI asks the window for the real one each time it has drawn, and ends the hover of a
/// sent event when that is somewhere else.
@MainActor private enum TestPointer {
    fileprivate static var place: (window: NSWindow, point: NSPoint)?
    private static let isInstalled: Bool = {
        guard
            let system = class_getInstanceMethod(
                NSWindow.self, #selector(getter: NSWindow.mouseLocationOutsideOfEventStream)),
            let test = class_getInstanceMethod(NSWindow.self, #selector(getter: NSWindow.testPointerLocation))
        else { return false }
        method_exchangeImplementations(system, test)
        return true
    }()

    static func place(at point: NSPoint, in window: NSWindow) {
        #expect(isInstalled)
        place = (window, point)
    }

    static func remove() { place = nil }

    /// Nothing reacts to a pointer that macOS hides: from a key press until the mouse moves, and on a locked screen.
    static var isHidden: Bool {
        // Not available in Swift, and there is nothing else that tells.
        typealias IsVisible = @convention(c) () -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGCursorIsVisible") else { return false }
        return unsafeBitCast(symbol, to: IsVisible.self)() == 0
    }
}

extension NSWindow {
    /// Exchanged with the system's method: calling it by its name calls that one.
    @objc fileprivate dynamic var testPointerLocation: NSPoint {
        if let place = TestPointer.place, place.window === self { return place.point }
        return self.testPointerLocation
    }
}
