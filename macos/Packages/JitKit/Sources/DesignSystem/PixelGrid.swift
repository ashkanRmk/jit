import AppKit

/// The device pixel grid a view draws on.
///
/// The workspace zoom magnifies whole points (`NSScrollView.magnification`), so a length that is a whole number
/// of points is rarely a whole number of device pixels: 26 pt at 125% on a 1x display is 32.5 px. A layer that
/// starts between two pixels is resampled when it is composited, which blurs its text, and Auto Layout's own
/// pixel rounding inside such a view may never settle. Lengths that decide where layers start (row heights,
/// manual frames) go through this grid.
public enum PixelGrid {
    /// Added to a distance that Auto Layout rounds, so that a tie always goes the same way.
    ///
    /// At some levels a distance ends exactly between two pixels: 6 points are 4.5 pixels at 75 %. Rounding noise then
    /// decided, and the same view was a pixel higher after zooming in than after zooming out. Too small to see.
    public static let tieBreak: CGFloat = 1.0 / 64

    static func round(_ pixels: CGFloat) -> CGFloat { (pixels + tieBreak).rounded() }
}

extension NSView {
    /// Device pixels per point in this view's coordinates: the display's backing scale times any magnification
    /// of an enclosing scroll view. 1 while the view is not in a window.
    public var devicePixelsPerPoint: CGFloat {
        guard window != nil else { return 1 }
        let scale = abs(convertToBacking(NSSize(width: 1, height: 1)).height)
        guard scale.isFinite, scale > 0 else { return 1 }
        // The conversion carries rounding noise (1.1 comes back as 1.1000000000000227).
        return (scale * 1_000_000).rounded() / 1_000_000
    }

    /// `length` as a whole number of device pixels, never less than one pixel.
    public func pixelAligned(_ length: CGFloat) -> CGFloat {
        let scale = devicePixelsPerPoint
        return max(1, PixelGrid.round(length * scale)) / scale
    }

    /// `rect`, in this view's coordinates, with each edge a whole number of device pixels from the view's
    /// origin. Unlike `backingAlignedRect`, the result does not depend on where the view's ancestors are at
    /// the moment of the call (they move by fractions of a pixel while a zoom change is laid out): a view on
    /// the grid, holding subviews placed with this, keeps them on the grid.
    public func pixelAligned(_ rect: NSRect) -> NSRect {
        guard window != nil else { return rect }
        let scale = devicePixelsPerPoint
        func aligned(_ value: CGFloat) -> CGFloat { PixelGrid.round(value * scale) / scale }
        let minX = aligned(rect.minX)
        let minY = aligned(rect.minY)
        return NSRect(x: minX, y: minY, width: aligned(rect.maxX) - minX, height: aligned(rect.maxY) - minY)
    }

    /// Moves the view's edges to the nearest device pixels, if they are between two. For views the system places.
    public func alignToPixels() {
        guard window != nil, let superview else { return }
        let target = superview.pixelAligned(frame)
        if !frame.isNearly(target) { frame = target }
    }

    /// Insets as whole device pixels (an inset of zero stays zero).
    public func pixelAligned(_ insets: NSEdgeInsets) -> NSEdgeInsets {
        let scale = devicePixelsPerPoint
        func aligned(_ value: CGFloat) -> CGFloat { PixelGrid.round(value * scale) / scale }
        return NSEdgeInsets(
            top: aligned(insets.top), left: aligned(insets.left), bottom: aligned(insets.bottom),
            right: aligned(insets.right))
    }
}

// AppKit controls are larger than the rectangle Auto Layout positions: a label extends 2 pt to each side, an
// image view 2.5 pt above and below. Auto Layout puts the alignment rectangle on whole pixels and adds these
// insets in points, so the control itself starts between two pixels: under the workspace zoom, and for the
// image view on any 1x display. Its text or image is then resampled (blurred). Whole-pixel insets avoid it.

// Auto Layout keeps the size it was told until it is invalidated, so both ask again when the grid changes
// (here for a new window or display; the canvas tells them about a new zoom).

// Neither is vibrant. The window server blends vibrant text and symbols with the glass behind them, and under the
// workspace zoom it cannot always: depending on zoom and window size the same label was then twice as bright.

/// A label for the zoomed workspace. See the notes above.
open class PixelAlignedLabel: NSTextField {
    open override var allowsVibrancy: Bool { false }
    open override var alignmentRectInsets: NSEdgeInsets { pixelAligned(super.alignmentRectInsets) }

    /// The text's width, plus what Auto Layout may take away when it rounds both edges of the label to device
    /// pixels: a label narrower than its text by any fraction shows an ellipsis ("L…al").
    ///
    /// And its height in whole device pixels. AppKit rounds that up where the label is in the window, so rounding
    /// noise there can make it a pixel higher than a text that needs no rounding.
    open override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        let scale = devicePixelsPerPoint
        if let text = cell?.cellSize.height, abs(size.height - 1 / scale - text) < 0.01 { size.height = text }
        guard size.width > 0, scale != scale.rounded() else { return size }
        size.width = ((size.width * scale - 0.01).rounded(.up) + 1) / scale
        return size
    }

    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        invalidateIntrinsicContentSize()
    }

    open override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        invalidateIntrinsicContentSize()
    }
}

/// An image view for the zoomed workspace. See the notes above. For AppKit parents only: in a SwiftUI host its insets
/// and the host's layout never agree, and AppKit ends the app after too many layout passes.
open class PixelAlignedImageView: NSImageView {
    open override var allowsVibrancy: Bool { false }
    open override var alignmentRectInsets: NSEdgeInsets { pixelAligned(super.alignmentRectInsets) }

    open override func layout() {
        super.layout()
        for view in subviews {
            let target = pixelAligned(view.frame)
            // Compared with a tolerance: the zoom's coordinate conversions carry rounding noise.
            if !view.frame.isNearly(target) { view.frame = target }
        }
    }

    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        invalidateIntrinsicContentSize()
    }

    open override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        invalidateIntrinsicContentSize()
    }
}

/// A borderless symbol button for the zoomed workspace. The system's button places its image itself, on macOS 26
/// between two pixels, so the symbol is an image view of our own; the button keeps clicks, keyboard and accessibility.
open class PixelAlignedSymbolButton: NSButton {
    private let symbol = PixelAlignedImageView()

    public init() {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        imagePosition = .noImage
        symbol.imageScaling = .scaleNone
        symbol.setAccessibilityElement(false)
        addSubview(symbol)
        updateColor()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The symbol to show (`image` stays empty, or the system would draw it as well).
    public var symbolImage: NSImage? {
        get { symbol.image }
        set {
            symbol.image = newValue
            needsLayout = true
        }
    }

    open override var isEnabled: Bool { didSet { updateColor() } }
    open override var isHighlighted: Bool { didSet { updateColor() } }

    /// On the accent-colored selection the symbol is as light as the row's text.
    public var isOnSelection = false { didSet { if isOnSelection != oldValue { updateColor() } } }

    private func updateColor() {
        symbol.contentTintColor =
            isOnSelection
            ? .alternateSelectedControlTextColor
            : (isEnabled ? ColorToken.textSecondary : ColorToken.textTertiary).nsColor
        // Borderless buttons dim while they are pressed.
        symbol.alphaValue = isHighlighted ? 0.5 : 1
    }

    open override func layout() {
        super.layout()
        let target = pixelAligned(bounds)
        if !symbol.frame.isNearly(target) { symbol.frame = target }
    }

    /// The symbol is a picture on the button, not something to click by itself.
    open override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
}

/// The show / hide button of an outline's row, on when the row is open. The system's takes its insets from the symbol
/// it shows: those are in points, so while the row is closed the button starts between two pixels.
public final class PixelAlignedDisclosureButton: PixelAlignedSymbolButton {
    public override init() {
        super.init()
        setAccessibilityRole(.disclosureTriangle)
        updateSymbol()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// A click changes the state without coming through here; the outline then sets it again.
    public override var state: NSControl.StateValue { didSet { updateSymbol() } }

    private func updateSymbol() {
        setAccessibilityLabel(state == .on ? "Hide" : "Show")
        symbolImage = NSImage(
            systemSymbolName: state == .on ? "chevron.down" : "chevron.forward", accessibilityDescription: nil)
    }
}

extension NSRect {
    fileprivate func isNearly(_ other: NSRect) -> Bool {
        abs(minX - other.minX) + abs(minY - other.minY) + abs(width - other.width) + abs(height - other.height) < 0.01
    }
}

/// Keeps a view that a table places on the device pixel grid.
///
/// A table stacks its rows, and its columns' cells, in points, and a source list adds its own insets and space
/// between sections, so under the workspace zoom they rarely start on a whole pixel. Each edge moves to the
/// nearest pixel; two views that share an edge move it to the same pixel, so no gap opens between them.
///
/// The table sets a frame once and not again when only the zoom or the display changes, so the frame it asked
/// for is kept, and aligned again then.
@MainActor private struct RequestedFrame {
    private var requested: NSRect?
    private(set) var isAligning = false

    mutating func request(_ frame: NSRect) { requested = frame }
    mutating func request(origin: NSPoint, in view: NSView) {
        requested = NSRect(origin: origin, size: requested?.size ?? view.frame.size)
    }
    mutating func request(size: NSSize, in view: NSView) {
        requested = NSRect(origin: requested?.origin ?? view.frame.origin, size: size)
    }
    mutating func begin() { isAligning = true }
    mutating func end() { isAligning = false }

    /// The requested frame with each edge on the nearest device pixel of the superview.
    ///
    /// A cell is as high as its row: no table here has space between its rows. And it is as wide as its column. The
    /// table rounds the frames of cells on their own, and does not always do it again when the zoom changes, so a
    /// cell could end a pixel before its row or its column, or a level look different after zooming in than after
    /// zooming out.
    func aligned(in view: NSView) -> NSRect? {
        guard let requested else { return nil }
        guard view.window != nil, let superview = view.superview else { return requested }
        guard let row = superview as? NSTableRowView else { return superview.pixelAligned(requested) }
        var frame = row.pixelAligned(place(of: view, in: row) ?? requested)
        frame.origin.y = 0
        frame.size.height = row.bounds.height
        return frame
    }

    /// Where the cell belongs in its row, without the table's rounding. Nil if only the table knows: the user is
    /// dragging a column, and the cells make room for it.
    private func place(of cell: NSView, in row: NSTableRowView) -> NSRect? {
        guard let table = row.superview as? NSTableView, (table.headerView?.draggedColumn ?? -1) < 0 else { return nil }
        let index = table.row(for: row)
        guard index >= 0 else { return nil }
        let column = table.column(for: cell)
        if column >= 0 { return table.convert(table.frameOfCell(atColumn: column, row: index), to: row) }
        guard let insets = (row as? PixelAlignedTableRowView)?.spanningCellInsets else { return nil }
        let isMirrored = table.userInterfaceLayoutDirection == .rightToLeft
        return NSRect(
            x: isMirrored ? insets.trailing : insets.leading, y: 0,
            width: row.bounds.width - insets.leading - insets.trailing, height: row.bounds.height)
    }
}

/// A cell that follows its row onto the device pixel grid.
@MainActor private protocol PixelAlignedCell: NSView { func pixelGridDidChange() }

extension PixelAlignedTableCellView: PixelAlignedCell {}
extension PixelAlignedView: PixelAlignedCell {}

/// A table row that sits on the device pixel grid.
open class PixelAlignedTableRowView: NSTableRowView {
    private var tableFrame = RequestedFrame()

    /// The room beside a cell that spans all columns (a source list's section title). The cell has no column to take
    /// its place from.
    public var spanningCellInsets: (leading: CGFloat, trailing: CGFloat)? {
        didSet { alignCells() }
    }

    private func alignCells() {
        for case let cell as any PixelAlignedCell in subviews { cell.pixelGridDidChange() }
    }

    open override var isSelected: Bool { didSet { updateButtons() } }
    open override var isEmphasized: Bool { didSet { updateButtons() } }

    open override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        updateButtons()
    }

    /// An outline's show / hide button is a view of the row, not of its cell.
    private func updateButtons() {
        for case let button as PixelAlignedSymbolButton in subviews {
            button.isOnSelection = interiorBackgroundStyle == .emphasized
        }
    }

    /// Aligns the frame again: the zoom or the display changed.
    public func pixelGridDidChange() {
        guard let target = tableFrame.aligned(in: self) else { return }
        tableFrame.begin()
        defer { tableFrame.end() }
        super.frame = target
        alignCells()
    }

    open override var frame: NSRect {
        get { super.frame }
        set {
            tableFrame.request(newValue)
            pixelGridDidChange()
        }
    }

    open override func setFrameOrigin(_ newOrigin: NSPoint) {
        if tableFrame.isAligning { return super.setFrameOrigin(newOrigin) }
        tableFrame.request(origin: newOrigin, in: self)
        pixelGridDidChange()
    }

    open override func setFrameSize(_ newSize: NSSize) {
        if tableFrame.isAligning { return super.setFrameSize(newSize) }
        tableFrame.request(size: newSize, in: self)
        pixelGridDidChange()
    }

    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pixelGridDidChange()
    }

    open override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        pixelGridDidChange()
    }
}

/// A table cell that sits on the device pixel grid. Auto Layout rounds a cell's subviews relative to the cell, so
/// a cell between two pixels puts every label and icon in it between two pixels as well.
open class PixelAlignedTableCellView: NSTableCellView {
    private var tableFrame = RequestedFrame()

    /// Aligns the frame again: the zoom or the display changed.
    public func pixelGridDidChange() {
        guard let target = tableFrame.aligned(in: self) else { return }
        tableFrame.begin()
        defer { tableFrame.end() }
        super.frame = target
    }

    open override var frame: NSRect {
        get { super.frame }
        set {
            tableFrame.request(newValue)
            pixelGridDidChange()
        }
    }

    open override func setFrameOrigin(_ newOrigin: NSPoint) {
        if tableFrame.isAligning { return super.setFrameOrigin(newOrigin) }
        tableFrame.request(origin: newOrigin, in: self)
        pixelGridDidChange()
    }

    open override func setFrameSize(_ newSize: NSSize) {
        if tableFrame.isAligning { return super.setFrameSize(newSize) }
        tableFrame.request(size: newSize, in: self)
        pixelGridDidChange()
    }

    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pixelGridDidChange()
    }

    open override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        pixelGridDidChange()
    }
}

/// A custom-drawn table cell that sits on the device pixel grid.
open class PixelAlignedView: NSView {
    private var tableFrame = RequestedFrame()

    /// Aligns the frame again: the zoom or the display changed.
    public func pixelGridDidChange() {
        guard let target = tableFrame.aligned(in: self) else { return }
        tableFrame.begin()
        defer { tableFrame.end() }
        super.frame = target
    }

    open override var frame: NSRect {
        get { super.frame }
        set {
            tableFrame.request(newValue)
            pixelGridDidChange()
        }
    }

    open override func setFrameOrigin(_ newOrigin: NSPoint) {
        if tableFrame.isAligning { return super.setFrameOrigin(newOrigin) }
        tableFrame.request(origin: newOrigin, in: self)
        pixelGridDidChange()
    }

    open override func setFrameSize(_ newSize: NSSize) {
        if tableFrame.isAligning { return super.setFrameSize(newSize) }
        tableFrame.request(size: newSize, in: self)
        pixelGridDidChange()
    }

    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pixelGridDidChange()
    }

    open override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        pixelGridDidChange()
    }
}
