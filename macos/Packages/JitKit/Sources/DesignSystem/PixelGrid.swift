import AppKit

/// The device pixel grid a view draws on.
///
/// The workspace zoom magnifies whole points (`NSScrollView.magnification`), so a length that is a whole number
/// of points is rarely a whole number of device pixels: 26 pt at 125% on a 1x display is 32.5 px. A layer that
/// starts between two pixels is resampled when it is composited, which blurs its text, and Auto Layout's own
/// pixel rounding inside such a view may never settle. Lengths that decide where layers start (row heights,
/// manual frames) go through this grid.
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
        return max(1, (length * scale).rounded()) / scale
    }

    /// `rect`, in this view's coordinates, with each edge a whole number of device pixels from the view's
    /// origin. Unlike `backingAlignedRect`, the result does not depend on where the view's ancestors are at
    /// the moment of the call (they move by fractions of a pixel while a zoom change is laid out): a view on
    /// the grid, holding subviews placed with this, keeps them on the grid.
    public func pixelAligned(_ rect: NSRect) -> NSRect {
        guard window != nil else { return rect }
        let scale = devicePixelsPerPoint
        func aligned(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let minX = aligned(rect.minX)
        let minY = aligned(rect.minY)
        return NSRect(x: minX, y: minY, width: aligned(rect.maxX) - minX, height: aligned(rect.maxY) - minY)
    }

    /// Insets as whole device pixels (an inset of zero stays zero).
    public func pixelAligned(_ insets: NSEdgeInsets) -> NSEdgeInsets {
        let scale = devicePixelsPerPoint
        func aligned(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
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

/// A label for the zoomed workspace. See the note above.
open class PixelAlignedLabel: NSTextField {
    open override var alignmentRectInsets: NSEdgeInsets { pixelAligned(super.alignmentRectInsets) }

    /// The text's width, plus what Auto Layout may take away when it rounds both edges of the label to device
    /// pixels: a label narrower than its text by any fraction shows an ellipsis ("L…al").
    open override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        let scale = devicePixelsPerPoint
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

/// An image view for the zoomed workspace. See the note above.
open class PixelAlignedImageView: NSImageView {
    open override var alignmentRectInsets: NSEdgeInsets { pixelAligned(super.alignmentRectInsets) }

    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        invalidateIntrinsicContentSize()
    }

    open override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        invalidateIntrinsicContentSize()
    }
}

extension NSView {
    /// `frame` (in the superview's coordinates) with each edge on the nearest device pixel.
    fileprivate func pixelAlignedFrame(_ frame: NSRect) -> NSRect {
        guard window != nil, let superview else { return frame }
        return superview.pixelAligned(frame)
    }
}

/// A table row that sits on the device pixel grid.
///
/// A table stacks its rows in points, and a source list adds its own space between sections, so under the
/// workspace zoom a row rarely starts on a whole pixel. Each edge moves to the nearest pixel; two rows that
/// share an edge move it to the same pixel, so no gap opens between them.
open class PixelAlignedTableRowView: NSTableRowView {
    open override var frame: NSRect {
        get { super.frame }
        set { super.frame = pixelAlignedFrame(newValue) }
    }

    open override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(pixelAlignedFrame(NSRect(origin: newOrigin, size: frame.size)).origin)
    }

    open override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(pixelAlignedFrame(NSRect(origin: frame.origin, size: newSize)).size)
    }
}

/// A table cell that sits on the device pixel grid.
///
/// A table places its cells with whole-point indentation, insets and spacing, which the workspace zoom turns
/// into fractions of a pixel. Auto Layout rounds a cell's subviews relative to the cell, so a cell between
/// two pixels puts every label and icon in it between two pixels as well.
open class PixelAlignedTableCellView: NSTableCellView {
    open override var frame: NSRect {
        get { super.frame }
        set { super.frame = pixelAlignedFrame(newValue) }
    }

    open override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(pixelAlignedFrame(NSRect(origin: newOrigin, size: frame.size)).origin)
    }

    open override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(pixelAlignedFrame(NSRect(origin: frame.origin, size: newSize)).size)
    }
}
