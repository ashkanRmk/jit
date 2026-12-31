import AppKit
import DesignSystem
import GitCore
import GitTestKit
import Services
import Testing

@testable import Features

/// The workspace zoom magnifies whole points, so geometry that is a whole number of points lands between
/// device pixels (blurred text) unless it goes through the pixel grid. Auto Layout inside such geometry may
/// also never settle: at 90% zoom on a 1x display the sidebar looped until AppKit aborted the app.
@MainActor @Suite(.serialized) struct PixelGridTests {
    /// How far the edges of `rect` (in `view`'s coordinates) are from whole device pixels of the window.
    private func offGrid(_ rect: NSRect, in view: NSView, edges: [KeyPath<NSRect, CGFloat>]) -> CGFloat {
        let scale = view.window?.backingScaleFactor ?? 1
        let inWindow = view.convert(rect, to: nil)
        return edges.map { abs(inWindow[keyPath: $0] * scale - (inWindow[keyPath: $0] * scale).rounded()) }.max() ?? 0
    }

    private func descendants<T: NSView>(of view: NSView, as type: T.Type) -> [T] {
        view.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] + descendants(of: $0, as: type) }
    }

    @Test func symbolButtonTakesClicksOnItsSymbol() {
        final class Target: NSObject {
            var clicks = 0
            @objc func clicked() { clicks += 1 }
        }
        let target = Target()
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let button = PixelAlignedSymbolButton()
        button.symbolImage = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        button.target = target
        button.action = #selector(Target.clicked)
        button.frame = NSRect(x: 40, y: 40, width: 20, height: 20)
        content.addSubview(button)
        content.layoutSubtreeIfNeeded()
        #expect(content.hitTest(NSPoint(x: 50, y: 50)) === button)
        #expect(content.hitTest(NSPoint(x: 10, y: 10)) === content)
        button.performClick(nil)
        #expect(target.clicks == 1)
        button.isEnabled = false
        button.performClick(nil)
        #expect(target.clicks == 1)
    }

    @Test func lengthsBecomeWholeDevicePixelsUnderMagnification() throws {
        _ = NSApplication.shared
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let probe = NSView(frame: NSRect(x: 10, y: 10, width: 100, height: 100))
        content.addSubview(probe)
        // Not in a window: nothing to align with.
        #expect(probe.devicePixelsPerPoint == 1)
        #expect(probe.pixelAligned(26) == 26)
        let viewport = WorkspaceZoomView()
        viewport.documentView = content
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.contentView = viewport
        for level in PreferencesStore.ZoomLevel.allCases {
            viewport.setZoom(CGFloat(level.factor))
            let scale = probe.devicePixelsPerPoint
            #expect(abs(scale - CGFloat(level.factor) * window.backingScaleFactor) < 0.0001)
            for length: CGFloat in [1, 22, 26, 28, 32, 34] {
                let pixels = probe.pixelAligned(length) * scale
                #expect(abs(pixels - pixels.rounded()) < 0.0001, "\(length) pt at \(level)")
                #expect(abs(probe.pixelAligned(length) - length) <= 0.5 / scale + 0.0001, "nearest pixel")
            }
            #expect(probe.pixelAligned(0.01) * scale >= 0.9999, "never thinner than one pixel")
            let insets = probe.pixelAligned(NSEdgeInsets(top: 5, left: 0, bottom: 3, right: 0.5))
            #expect(insets.left == 0)
            for inset in [insets.top, insets.bottom, insets.right] {
                #expect(abs(inset * scale - (inset * scale).rounded()) < 0.0001)
            }
        }
    }

    /// AppKit rounds a label's height up to device pixels in the window's coordinates. At a few places rounding noise
    /// made that a pixel more, so a sidebar title was higher after zooming out than after zooming in.
    @Test func aLabelIsAsHighAtEveryPlace() {
        _ = NSApplication.shared
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let viewport = WorkspaceZoomView()
        viewport.documentView = content
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .borderless, backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = viewport
        defer { window.close() }
        // A text whose height is a whole number of points: nothing to round at 100 %.
        let label = PixelAlignedLabel(labelWithString: "Local")
        label.font = GraphTypography.sidebarSection
        content.addSubview(label)
        for level in PreferencesStore.ZoomLevel.allCases + [.percent100] {
            viewport.magnification = CGFloat(level.factor)
            var heights: Set<CGFloat> = []
            for step in 0..<400 {
                // Places the zoom leads to: whole pixels of another level.
                let y = CGFloat(step) * 1.7 / 1.1
                content.setFrameSize(NSSize(width: 1500, height: 622 / CGFloat(level.factor) + y))
                label.setFrameOrigin(NSPoint(x: 40, y: y))
                label.invalidateIntrinsicContentSize()
                heights.insert((label.intrinsicContentSize.height * 100).rounded() / 100)
            }
            #expect(heights.count == 1, "\(Int(level.factor * 100)) %: \(heights.sorted())")
        }
    }

    @Test func sidebarAndGraphRowsSitOnDevicePixelsAtEveryZoom() async throws {
        _ = NSApplication.shared
        let sandbox = try GitSandbox()
        let repo = try await sandbox.makeRepository()
        try repo.write("a.swift", "let a = 1\n")
        try await repo.commit("First")
        try repo.write("a.swift", "let a = 2\n")
        try await repo.commit("Second")
        try await repo.branch("feature/pixels")
        let model = ClosedTabDeallocatesTests.makeModel(sandbox)
        model.restore(nil)
        let controller = MainWindowController(model: model)
        controller.showWindow(nil)
        defer { controller.close() }
        model.stayInForeground()
        model.open(URL(fileURLWithPath: repo.path))
        await model.settleOpen()
        #expect(await ClosedTabDeallocatesTests.waitUntil { controller.activeGraph?.selectedOID != nil })
        let window = try #require(controller.window)
        // The size the layout loop was found at.
        window.setContentSize(NSSize(width: 1180, height: 760))
        let graph = try #require(controller.activeGraph)
        let viewport = controller.workspace
        let outline = try #require(descendants(of: viewport, as: NavigatorOutlineView.self).first)
        #expect(
            await ClosedTabDeallocatesTests.waitUntil {
                outline.numberOfRows > 2 && graph.tableView.numberOfRows > 1
            })
        let vertical: [KeyPath<NSRect, CGFloat>] = [\.minY, \.maxY]
        let all: [KeyPath<NSRect, CGFloat>] = [\.minX, \.minY, \.maxX, \.maxY]
        for level in PreferencesStore.ZoomLevel.allCases {
            model.preferences.zoomLevel = level
            #expect(await ClosedTabDeallocatesTests.waitUntil { abs(viewport.zoomFactor - level.factor) < 0.001 })
            // A layout that never settles raises here (AppKit aborts on more passes than views).
            window.layoutIfNeeded()
            await ClosedTabDeallocatesTests.spin(60)
            window.layoutIfNeeded()
            for row in 0..<outline.numberOfRows {
                guard let rowView = outline.rowView(atRow: row, makeIfNecessary: false) else { continue }
                #expect(
                    offGrid(rowView.bounds, in: rowView, edges: vertical) < 0.01,
                    "sidebar row \(row) at \(level): \(rowView.convert(rowView.bounds, to: nil)) in the window")
            }
            for row in 0..<min(graph.tableView.numberOfRows, 8) {
                #expect(
                    offGrid(graph.tableView.rect(ofRow: row), in: graph.tableView, edges: vertical) < 0.01,
                    "graph row \(row) at \(level)")
            }
            let cells = descendants(of: outline, as: NavigatorCellView.self).filter { !$0.isHiddenOrHasHiddenAncestor }
            #expect(!cells.isEmpty)
            for cell in cells {
                #expect(
                    offGrid(cell.bounds, in: cell, edges: all) < 0.01,
                    "sidebar cell at \(level): \(cell.convert(cell.bounds, to: nil)) in the window")
                // Labels: the leading edge is where their text starts.
                for label in descendants(of: cell, as: PixelAlignedLabel.self) where !label.isHidden {
                    #expect(offGrid(label.bounds, in: label, edges: [\.minX]) < 0.01, "label at \(level)")
                }
                for icon in descendants(of: cell, as: PixelAlignedImageView.self) where !icon.isHidden {
                    #expect(offGrid(icon.bounds, in: icon, edges: all) < 0.01, "icon at \(level)")
                }
                // The action button (clean up, create tag, …) is the frame that used to loop.
                for button in descendants(of: cell, as: NSButton.self) where !button.isHidden {
                    #expect(offGrid(button.bounds, in: button, edges: all) < 0.01, "action button at \(level)")
                }
            }
        }
    }
}
