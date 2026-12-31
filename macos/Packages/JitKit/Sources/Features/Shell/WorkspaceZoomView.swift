import AppKit
import DesignSystem

/// Native coordinate-space magnification scales the entire workspace, including AppKit drawing and
/// SwiftUI hosts. Layout uses logical points, so hit targets, row heights, icons and fonts stay aligned.
/// At small window sizes the canvas scrolls rather than squeezing panels below their supported widths.
@MainActor
final class WorkspaceZoomView: NSScrollView {
    private(set) var zoomFactor: CGFloat = 1
    private(set) lazy var aligner = ScrollPixelAligner(workspace: self)

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        automaticallyAdjustsContentInsets = false
        // `layout()` decides when there is a scroll bar.
        autohidesScrollers = false
        SlimScrollBars.install()
        verticalScroller = SlimScroller()
        horizontalScroller = SlimScroller()
        minMagnification = 0.75
        maxMagnification = 1.5
        // Zoom is changed by the View menu, not an accidental trackpad pinch.
        allowsMagnification = false
        _ = aligner
    }

    convenience init() { self.init(frame: .zero) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setZoom(_ factor: CGFloat) {
        zoomFactor = min(maxMagnification, max(minMagnification, factor))
        magnification = zoomFactor
        needsLayout = true
        layoutSubtreeIfNeeded()
        if let documentView {
            func updateHosts(_ view: NSView) {
                let aware = view as? any WorkspaceZoomAware
                aware?.canvasZoomDidChange()
                // A SwiftUI host scales everything below it itself.
                guard aware?.ownsZoomOfSubviews != true else { return }
                for child in view.subviews { updateHosts(child) }
            }
            updateHosts(documentView)
            layoutSubtreeIfNeeded()
            // NSScrollView normally preserves its centre, which can hide the sidebar when zooming in.
            let top = documentView.isFlipped ? 0 : max(0, documentView.bounds.height - contentView.bounds.height)
            contentView.scroll(to: NSPoint(x: 0, y: top))
            reflectScrolledClipView(contentView)
            aligner.alignAll()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        aligner.alignAll()
    }

    override func layout() {
        let overflow = overflow()
        if hasHorizontalScroller != overflow.horizontal { hasHorizontalScroller = overflow.horizontal }
        if hasVerticalScroller != overflow.vertical { hasVerticalScroller = overflow.vertical }
        super.layout()
        guard let documentView else { return }
        // Keep a complete usable workbench at high zoom. Nested graph/diff lists retain their own scroll.
        let size = NSSize(
            width: max(PanelMetrics.windowMinWidth, contentView.bounds.width),
            height: max(PanelMetrics.workspaceMinHeight, contentView.bounds.height))
        if documentView.frame.size != size { documentView.setFrameSize(size) }
        documentView.layoutSubtreeIfNeeded()
    }

    /// The directions in which the smallest workbench does not fit into the window.
    ///
    /// Automatically hidden scroll bars cannot answer this: while the zoom grows, the canvas still has its
    /// previous size and does not fit for a moment. Bars that take room (a mouse is attached) appeared then, the
    /// canvas was laid out beside them, and the room they left stayed empty.
    private func overflow() -> (horizontal: Bool, vertical: Bool) {
        let bar =
            scrollerStyle == .legacy ? SlimScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        // Half a point: a window at the exact minimum does not scroll because of rounding.
        func exceeds(_ minimum: CGFloat, _ available: CGFloat) -> Bool { minimum * zoomFactor > available + 0.5 }
        var horizontal = exceeds(PanelMetrics.windowMinWidth, frame.width)
        let vertical = exceeds(PanelMetrics.workspaceMinHeight, frame.height - (horizontal ? bar : 0))
        if vertical { horizontal = exceeds(PanelMetrics.windowMinWidth, frame.width - bar) }
        return (horizontal, vertical)
    }
}
