import AppKit
import DesignSystem
import SwiftUI

@MainActor
protocol WorkspaceDraggingHandler: AnyObject {
    func updateDrag(_ sender: any NSDraggingInfo) -> NSDragOperation
    func exitDrag()
    func performDrag(_ sender: any NSDraggingInfo) -> Bool
}

/// A view whose geometry depends on the workspace zoom: the canvas tells it when the zoom changes.
///
/// SwiftUI must scale its own content and gestures: its hosts counter the canvas transform at the hosting
/// boundary, then apply the same scale inside SwiftUI so drawing and pointer targets stay together.
/// AppKit tables re-align their rows with the device pixel grid (`NSView.pixelAligned`).
@MainActor
protocol WorkspaceZoomAware: AnyObject {
    func canvasZoomDidChange()
    /// True for a view that applies the zoom to its own subviews: the canvas does not look below it.
    var ownsZoomOfSubviews: Bool { get }
}

extension WorkspaceZoomAware {
    var ownsZoomOfSubviews: Bool { false }
}

extension PixelAlignedLabel: WorkspaceZoomAware {
    func canvasZoomDidChange() { invalidateIntrinsicContentSize() }
}

extension PixelAlignedImageView: WorkspaceZoomAware {
    func canvasZoomDidChange() {
        invalidateIntrinsicContentSize()
        needsLayout = true
    }
}

extension PixelAlignedTableRowView: WorkspaceZoomAware {
    func canvasZoomDidChange() { pixelGridDidChange() }
}

extension PixelAlignedTableCellView: WorkspaceZoomAware {
    func canvasZoomDidChange() { pixelGridDidChange() }
}

extension PixelAlignedView: WorkspaceZoomAware {
    func canvasZoomDidChange() { pixelGridDidChange() }
}

@MainActor
final class WorkspaceHostingView<Content: View>: NSView, WorkspaceZoomAware {
    var rootView: Content {
        didSet { naturalSize = nil; updateRoot(); invalidateIntrinsicContentSize() }
    }
    var sizingOptions: NSHostingSizingOptions = [.intrinsicContentSize] {
        didSet { naturalSize = nil; needsLayout = true; invalidateIntrinsicContentSize() }
    }
    var safeAreaRegions: SafeAreaRegions = [] {
        didSet { hosting.safeAreaRegions = safeAreaRegions }
    }
    var providesIntrinsicWidth = true {
        didSet { invalidateIntrinsicContentSize() }
    }
    /// Optional workbench-specific native input routing. Ordinary hosts retain their responder behavior.
    var keyEventHandler: ((NSEvent) -> Bool)?
    override var acceptsFirstResponder: Bool { keyEventHandler != nil }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if keyEventHandler?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if keyEventHandler?(event) != true { super.keyDown(with: event) }
    }

    weak var draggingHandler: (any WorkspaceDraggingHandler)? {
        didSet {
            if draggingHandler != nil { registerForDraggedTypes([.string]) } else { unregisterDraggedTypes() }
        }
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingHandler?.updateDrag(sender) ?? super.draggingEntered(sender)
    }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingHandler?.updateDrag(sender) ?? super.draggingUpdated(sender)
    }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { draggingHandler?.exitDrag() }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        draggingHandler?.updateDrag(sender).contains(.move) ?? false
    }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        draggingHandler?.performDrag(sender) ?? false
    }
    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) { draggingHandler?.exitDrag() }
    override func wantsPeriodicDraggingUpdates() -> Bool { false }

    private var naturalSize: NSSize?
    private var lastWidth: CGFloat = -1
    private var factor: CGFloat = 1
    private let hosting: SwiftUI.NSHostingView<ScaledWorkspaceContent<Content>>

    init(rootView: Content) {
        self.rootView = rootView
        hosting = SwiftUI.NSHostingView(rootView: ScaledWorkspaceContent(content: rootView))
        super.init(frame: .zero)
        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.safeAreaRegions = []
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        guard sizingOptions.contains(.intrinsicContentSize) else {
            return NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        }
        if let naturalSize {
            return NSSize(
                width: providesIntrinsicWidth ? naturalSize.width : NSView.noIntrinsicMetric, height: naturalSize.height
            )
        }
        let saved = hosting.rootView
        hosting.rootView = ScaledWorkspaceContent(
            content: rootView,
            logicalSize: frame.width > 0 ? NSSize(width: frame.width, height: 0) : nil, factor: factor,
            naturalHeight: true, measuring: true)
        var size = hosting.intrinsicContentSize
        hosting.rootView = saved
        size = NSSize(width: size.width / factor, height: size.height / factor)
        if frame.width > 0 { size.width = frame.width }
        naturalSize = size
        return NSSize(width: providesIntrinsicWidth ? size.width : NSView.noIntrinsicMetric, height: size.height)
    }

    override var fittingSize: NSSize { intrinsicContentSize }

    var ownsZoomOfSubviews: Bool { true }

    func canvasZoomDidChange() {
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let nextFactor = canvasFactor
        let size = frame.size
        let hasIntrinsicSize = sizingOptions.contains(.intrinsicContentSize)
        if factor != nextFactor || lastWidth != size.width {
            factor = nextFactor
            lastWidth = size.width
            naturalSize = nil
            if hasIntrinsicSize { invalidateIntrinsicContentSize() }
        }
        // The frame is a whole number of device pixels in the zoomed canvas; multiplying the zoom back in
        // leaves rounding noise (279.99999999999994), which SwiftUI would lay out as a different size.
        let pixels = window?.backingScaleFactor ?? 1
        let physical = NSSize(
            width: (size.width * factor * pixels).rounded() / pixels,
            height: (size.height * factor * pixels).rounded() / pixels)
        if bounds.size != physical { setBoundsSize(physical) }
        if hosting.frame != bounds { hosting.frame = bounds }
        // Replacing the SwiftUI root schedules another layout pass. Only do it when its inputs change.
        let hosted = hosting.rootView
        if hosted.logicalSize != size || hosted.factor != factor || hosted.naturalHeight != hasIntrinsicSize {
            updateRoot()
        }
    }

    private func updateRoot() {
        hosting.rootView = ScaledWorkspaceContent(
            content: rootView, logicalSize: frame.size, factor: factor,
            naturalHeight: sizingOptions.contains(.intrinsicContentSize),
            measured: { [weak self] size in
                guard let self, self.sizingOptions.contains(.intrinsicContentSize) else { return }
                // The same size apart from rounding noise must not start another layout.
                if let known = self.naturalSize, abs(known.width - size.width) < 0.01,
                    abs(known.height - size.height) < 0.01
                {
                    return
                }
                self.naturalSize = size
                self.invalidateIntrinsicContentSize()
            })
    }
}

private struct ScaledWorkspaceContent<Content: View>: View {
    @Environment(\.displayScale) private var displayScale
    let content: Content
    var logicalSize: NSSize?
    var factor: CGFloat = 1
    var naturalHeight = false
    var measuring = false
    var measured: (NSSize) -> Void = { _ in }

    var body: some View {
        ZoomedSize(factor: factor) {
            WholePixelHeight(scale: displayScale * factor) {
                content
                    .frame(
                        width: logicalSize?.width, height: naturalHeight ? nil : logicalSize?.height,
                        alignment: .topLeading)
            }
            .environment(\.workspaceZoomFactor, factor)
            // On a panel's glass SwiftUI has the system blend its text fields with what is behind them, which macOS 26
            // does in some states of the window. The content has colors of its own and needs no blending.
            .environment(\.backgroundMaterial, nil)
            // SwiftUI lays this out in logical points and the scale below zooms it. Rounding the layout to
            // the pixels it will occupy after that scale keeps text, shapes and AppKit controls on the device
            // pixel grid; rounded to logical points they land between pixels and are resampled (blurred).
            .environment(\.displayScale, displayScale * factor)
            .scaleEffect(factor, anchor: .topLeading)
        }
        .onGeometryChange(for: NSSize.self) {
            NSSize(width: $0.size.width / factor, height: $0.size.height / factor)
        } action: {
            measured($0)
        }
        .frame(
            width: logicalSize.map { $0.width * factor },
            height: measuring ? nil : logicalSize.map { $0.height * factor },
            alignment: .topLeading)
    }
}

/// Takes the room its zoomed content has on screen.
///
/// `scaleEffect` leaves the layout size as it was, and SwiftUI rounds sizes outside of it to whole logical points:
/// 24.44 points, which are 22 pixels at 90 %, became 24 or 25, depending on the level one came from. On screen the
/// height is a whole number of pixels, and there is nothing to round.
private struct ZoomedSize: Layout {
    let factor: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let size = subviews.first?.sizeThatFits(logical(proposal)) else { return .zero }
        // 22.000000000000004 would be rounded up to 23.
        func zoomed(_ length: CGFloat) -> CGFloat { (length * factor * 1024).rounded() / 1024 }
        return CGSize(width: zoomed(size.width), height: zoomed(size.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: logical(proposal))
    }

    private func logical(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: proposal.width.map { $0 / factor }, height: proposal.height.map { $0 / factor })
    }
}

/// Gives its content a height of whole device pixels, rounded up.
///
/// The measured height becomes the host's intrinsic height, and so its frame. A height between two pixels
/// (74.5 points) is reported rounded down in one frame and up in the next, so the two never agree and AppKit
/// ends the app after too many layout passes.
private struct WholePixelHeight: Layout {
    let scale: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let size = subviews.first?.sizeThatFits(proposal) else { return .zero }
        // The small allowance keeps 56.0000001 pixels at 56.
        return CGSize(width: size.width, height: (size.height * scale - 0.01).rounded(.up) / scale)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

extension NSView {
    /// The zoom of the workspace canvas this view is in.
    fileprivate var canvasFactor: CGFloat {
        var ancestor = superview
        while let view = ancestor {
            if let viewport = view as? WorkspaceZoomView { return viewport.zoomFactor }
            ancestor = view.superview
        }
        return 1
    }
}

@MainActor
final class WorkspaceHostingController<Content: View>: NSViewController {
    var rootView: Content
    var sizingOptions: NSHostingSizingOptions = []

    init(rootView: Content) {
        self.rootView = rootView
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        let host = WorkspaceHostingView(rootView: rootView)
        host.sizingOptions = sizingOptions
        view = host
    }
}
