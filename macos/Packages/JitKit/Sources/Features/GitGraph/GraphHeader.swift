import AppKit
import DesignSystem

// The history's column titles. The system's header places its dividers in points: under the workspace zoom they are
// missing at some levels, short at others and as high as the header at others. Jit draws the two lines itself, on
// whole device pixels; titles, clicks and reordering stay the system's.

/// A column title with a divider at the column's trailing edge.
final class GraphHeaderCell: NSTableHeaderCell {
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        (isHighlighted ? ColorToken.surfaceRaised : ColorToken.surfaceCanvas).nsColor.setFill()
        cellFrame.fill()
        // The cell writes at the top of its frame: the title gets a frame of its own height, in the middle.
        let height = min(attributedStringValue.size().height, cellFrame.height)
        let title = NSRect(
            x: cellFrame.minX, y: cellFrame.midY - height / 2, width: cellFrame.width, height: height)
        drawInterior(withFrame: controlView.pixelAligned(title), in: controlView)
        ColorToken.borderSubtle.nsColor.setFill()
        let area = controlView.pixelAligned(cellFrame.insetBy(dx: 0, dy: Space.s3))
        let line = controlView.pixelAligned(Border.hairline)
        NSRect(x: area.maxX - line, y: area.minY, width: line, height: area.height).fill()
    }

    override func highlight(_ flag: Bool, withFrame cellFrame: NSRect, in controlView: NSView) {
        isHighlighted = flag
        draw(withFrame: cellFrame, in: controlView)
    }
}

/// The header row: the canvas's surface, divided from the first commit by a hairline.
final class GraphHeaderView: NSTableHeaderView {
    private var columns: GraphTableView? { tableView as? GraphTableView }

    // Column edges follow the mouse the same way as between the rows. The system's own resizing ignores the workspace
    // zoom: at 125 % an edge moved a quarter further than the mouse.
    override func mouseDown(with event: NSEvent) {
        let shown = tableView?.tableColumns.filter { !$0.isHidden }
        if columns?.beginResizing(with: event, columns: shown) != true { super.mouseDown(with: event) }
    }

    override func mouseDragged(with event: NSEvent) {
        if columns?.continueResizing(with: event) != true { super.mouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        if columns?.endResizing() != true { super.mouseUp(with: event) }
    }

    override func draw(_ dirtyRect: NSRect) {
        ColorToken.surfaceCanvas.nsColor.setFill()
        dirtyRect.fill()
        super.draw(dirtyRect)
        // The system ends the header with a line of one point: one to three pixels, depending on the zoom.
        let line = pixelAligned(Border.hairline)
        let systemLine = pixelAligned(Border.emphasis) + line
        ColorToken.surfaceCanvas.nsColor.setFill()
        NSRect(x: bounds.minX, y: bounds.maxY - systemLine, width: bounds.width, height: systemLine).fill()
        ColorToken.borderSubtle.nsColor.setFill()
        NSRect(x: bounds.minX, y: bounds.maxY - line, width: bounds.width, height: line).fill()
    }
}
