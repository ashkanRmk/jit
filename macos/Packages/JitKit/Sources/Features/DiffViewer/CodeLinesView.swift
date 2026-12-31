import AppKit
import CoreText
import DesignSystem
import GitCore
import Services

/// What one cell (one column of one row) shows.
public struct CodeCell: Sendable, Equatable {
    public enum Kind: UInt8, Sendable {
        case context, added, deleted
        /// Side-by-side filler opposite an addition or deletion.
        case filler
        /// `@@ … @@` header, collapsed-context gap, or file header: one full-width row.
        case hunk, gap, file
        /// Conflict resolver (P4.12): an unresolved block's line, a resolved block's line, a marker line.
        case conflict, resolved, marker
    }

    public var kind: Kind
    public var oldNumber: Int?
    public var newNumber: Int?
    public var text: String
    /// "No newline at end of file" and similar, drawn dimmed after the text.
    public var note: String?

    public init(kind: Kind, oldNumber: Int? = nil, newNumber: Int? = nil, text: String = "", note: String? = nil) {
        self.kind = kind
        self.oldNumber = oldNumber
        self.newNumber = newNumber
        self.text = text
        self.note = note
    }

    public var isFullWidth: Bool { kind == .hunk || kind == .gap || kind == .file }
}

/// Supplies rows on demand; only visible rows are asked for (ADR-0011).
@MainActor public protocol CodeLinesDataSource: AnyObject {
    var rowCount: Int { get }
    /// 1 (unified, full file) or 2 (side by side).
    var columnCount: Int { get }
    /// Longest text in characters (sets the scrollable width; monospaced font).
    var maxColumnCharacters: Int { get }
    /// Widest line number, for the gutter.
    var maxLineNumber: Int { get }
    /// Number columns per text column (2 for a unified diff: old and new; 1 otherwise).
    var lineNumberColumns: Int { get }
    func cell(row: Int, column: Int) -> CodeCell
    func isSelected(row: Int, column: Int) -> Bool
    /// UTF-16 ranges to highlight (search matches); `current` is the focused match.
    func highlights(row: Int, column: Int) -> (ranges: [NSRange], current: NSRange?)
    /// Word-level changed ranges (UTF-16) inside an added/deleted line.
    func emphasis(row: Int, column: Int) -> [NSRange]
    /// Syntax colours (UTF-16 ranges) for the cell's text.
    func syntax(row: Int, column: Int) -> [(NSRange, NSColor)]
}

extension CodeLinesDataSource {
    public var lineNumberColumns: Int { columnCount == 1 ? 2 : 1 }
    public func emphasis(row: Int, column: Int) -> [NSRange] { [] }
    public func syntax(row: Int, column: Int) -> [(NSRange, NSColor)] { [] }
}

@MainActor public protocol CodeLinesDelegate: AnyObject {
    func codeLines(_ view: CodeLinesView, clickedRow row: Int, column: Int, modifiers: NSEvent.ModifierFlags)
    func codeLines(_ view: CodeLinesView, draggedTo row: Int, column: Int)
    func codeLines(_ view: CodeLinesView, keyDown event: NSEvent) -> Bool
    func codeLinesCopyText(_ view: CodeLinesView) -> String?
    func codeLines(_ view: CodeLinesView, accessibilityLabelFor row: Int) -> String
    /// VoiceOver actions for a row (P6.10: select, extend, stage/unstage/discard selected lines).
    func codeLines(_ view: CodeLinesView, accessibilityActionsFor row: Int) -> [NSAccessibilityCustomAction]
}

extension CodeLinesDelegate {
    public func codeLines(_ view: CodeLinesView, accessibilityActionsFor row: Int) -> [NSAccessibilityCustomAction] {
        []
    }
}

/// A virtualized code/diff renderer (ADR-0011): fixed row height, draws only the rows in the dirty rect,
/// caches `CTLine`s for recently drawn rows, gutters and backgrounds drawn directly. Content layer:
/// opaque, no glass. Reused by blame (P3.9) and the Phase 4 conflict resolver.
public final class CodeLinesView: NSView {
    public weak var dataSource: (any CodeLinesDataSource)? {
        didSet { reloadData() }
    }
    public weak var delegate: (any CodeLinesDelegate)?

    public private(set) var font = CodeTextScale.font(step: CodeLinesView.preferredTextSizeStep)
    /// View ▸ Larger / Smaller Code Text (P6.10). Follows the preference unless set explicitly.
    public var textSizeStep = CodeLinesView.preferredTextSizeStep {
        didSet {
            guard textSizeStep != oldValue else { return }
            font = CodeTextScale.font(step: textSizeStep)
            measureFont()
            clearCache()
            reloadData()
        }
    }
    /// The saved preference (`PreferencesStore.codeTextSize`, standard defaults).
    static var preferredTextSizeStep: Int { UserDefaults.standard.integer(forKey: "codeTextSize") }
    nonisolated(unsafe) private var textSizeObserver: (any NSObjectProtocol)?
    nonisolated(unsafe) private var trimObserver: (any NSObjectProtocol)?
    nonisolated(unsafe) private var displayOptionsObserver: (any NSObjectProtocol)?
    /// Cached `CTLine`s (tests: bounded by `CacheLimits.codeLines`).
    var cachedLineCount: Int { cache.count }
    public private(set) var rowHeight: CGFloat = TypeToken.monoBody.lineHeight
    public private(set) var characterWidth: CGFloat = 7
    /// Spaces per tab.
    public var tabWidth = 4 { didSet { clearCache() } }
    /// Draws `·` for spaces and `→` for tabs.
    public var showsWhitespace = false { didSet { clearCache() } }
    /// Extra gutter on the left of each column (blame, Phase 4 markers).
    public var leadingGutter: CGFloat = 0 { didSet { reloadData() } }
    /// Drawn in `leadingGutter` for each row (blame).
    public var drawLeadingGutter: ((_ row: Int, _ rect: NSRect) -> Void)?
    /// A click inside `leadingGutter`.
    public var onGutterClick: ((Int) -> Void)?
    /// Tooltip text for a row (blame hover).
    public var toolTipProvider: ((Int) -> String?)? {
        didSet {
            removeAllToolTips()
            if toolTipProvider != nil { addToolTip(bounds, owner: self, userData: nil) }
        }
    }

    /// Soft wrap (0.0.3): a line longer than the pane continues on the next visual line instead of scrolling
    /// sideways. Rows then have different heights (`rowOffsets`); lines break by character count (monospaced).
    public var wrapsLines = false {
        didSet { if wrapsLines != oldValue { reloadData() } }
    }
    /// Top of every row plus the total height; `nil` while every row is one line high.
    private var rowOffsets: [CGFloat]?
    /// Characters per visual line while wrapping.
    public private(set) var wrapCapacity = Int.max

    /// Side by side without wrapping: how far the text of each half can scroll sideways (both halves together;
    /// the line-number gutters stay put). 0 when nothing is wider than its half.
    public private(set) var horizontalOverflow: CGFloat = 0
    /// The clip view's x when the rows were last drawn: a sideways scroll redraws the whole pane.
    private var drawnOriginX: CGFloat = 0
    nonisolated(unsafe) private var scrollObservers: [any NSObjectProtocol] = []

    /// Laid-out text of one cell plus its word-level changes (display UTF-16 ranges), drawn as rectangles.
    private struct RenderedCell {
        let lines: [CTLine]
        let emphasis: [NSRange]
    }

    private var cache: [CacheKey: RenderedCell] = [:]
    private var cacheOrder: [CacheKey] = []
    private static let cacheLimit = CacheLimits.codeLines
    private var accessibilityRows: [Int: CodeRowElement] = [:]

    private struct CacheKey: Hashable {
        let row: Int
        let column: Int
        let generation: Int
    }
    private var generation = 0

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        measureFont()
        textSizeObserver = NotificationCenter.default.addObserver(
            forName: PreferencesStore.codeTextSizeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.textSizeStep = Self.preferredTextSizeStep }
        }
        displayOptionsObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
        trimObserver = NotificationCenter.default.addObserver(
            forName: CacheLimits.trimNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.clearCache(releasingStorage: true) }
        }
        setAccessibilityRole(.list)
        setAccessibilityLabel("Diff")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        textSizeObserver.map(NotificationCenter.default.removeObserver)
        trimObserver.map(NotificationCenter.default.removeObserver)
        displayOptionsObserver.map(NSWorkspace.shared.notificationCenter.removeObserver)
        scrollObservers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Follows its scroll view: the lines are laid out for its room, and side by side draws relative to the visible
    /// rect, so a sideways scroll must repaint, not just copy.
    public override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        scrollObservers.forEach(NotificationCenter.default.removeObserver)
        scrollObservers = []
        guard let clip = superview as? NSClipView, let scroll = enclosingScrollView else { return }
        // `reloadData` decides which scroll bars there are.
        scroll.autohidesScrollers = false
        clip.postsBoundsChangedNotifications = true
        scroll.postsFrameChangedNotifications = true
        scrollObservers = [
            NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.horizontalOverflow > 0,
                        abs(self.visibleRect.minX - self.drawnOriginX) > 0.25
                    else { return }
                    self.needsDisplay = true
                }
            },
            NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: scroll, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.roomChanged() }
            },
            // A mouse was attached or removed. A turn later: the scroll view learns of it the same way.
            NotificationCenter.default.addObserver(
                forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                DispatchQueue.main.async { self?.roomChanged() }
            },
        ]
    }

    public override var isFlipped: Bool { true }
    public override var isOpaque: Bool { true }
    public override var acceptsFirstResponder: Bool { true }
    public override var wantsUpdateLayer: Bool { false }

    private func measureFont() {
        let attributed = NSAttributedString(string: "0", attributes: [.font: font])
        let line = CTLineCreateWithAttributedString(attributed)
        characterWidth = CTLineGetTypographicBounds(line, nil, nil, nil)
        rowHeight = max(TypeToken.monoBody.lineHeight, ceil(font.ascender - font.descender + font.leading) + 2)
    }

    // MARK: Geometry

    public var gutterWidth: CGFloat {
        let digits = max(3, String(dataSource?.maxLineNumber ?? 0).count)
        let numbers = dataSource?.lineNumberColumns ?? 2
        return leadingGutter + CGFloat(numbers * digits) * characterWidth + CGFloat(numbers) * Space.s4 + Space.s5
    }

    /// Longest part of one line that is laid out and drawn (UTF-16 units). A minified file's single 5 MB line
    /// otherwise costs hundreds of MB of glyph storage and GPU surfaces (P6.6, large-diff benchmark); the rest
    /// of such a line is summarized as "+N characters not shown". Copy and line actions use the document.
    public static let maxRenderedCharacters = CacheLimits.renderedLineCharacters

    /// What the scroll view has for the lines: its size without the part under the pane's own header, and what a
    /// scroll bar takes from it (nothing if the bars float).
    private struct Room: Equatable {
        var size: NSSize
        var scrollBar: CGFloat
    }

    private var room: Room? {
        guard let scroll = enclosingScrollView else { return nil }
        let insets = scroll.contentInsets
        return Room(
            size: NSSize(
                width: scroll.frame.width - insets.left - insets.right,
                height: scroll.frame.height - insets.top - insets.bottom),
            scrollBar: scroll.scrollerStyle == .legacy
                ? SlimScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0)
    }
    private var laidOutRoom: Room?
    /// The width left beside the vertical scroll bar.
    private var paneInScrollView: CGFloat?

    private func roomChanged() {
        if room != laidOutRoom { reloadData() }
    }

    /// The pane's width (without a scroll view, e.g. in tests: the frame minus the sideways overflow).
    private var visibleWidth: CGFloat { paneInScrollView ?? bounds.width - horizontalOverflow }

    /// Width a column needs to show its longest line unwrapped.
    private var contentColumnWidth: CGFloat {
        // Room for the longest rendered prefix plus its "not shown" note.
        let characters = min(dataSource?.maxColumnCharacters ?? 0, Self.maxRenderedCharacters + 40)
        return gutterWidth + CGFloat(characters) * characterWidth + Space.s8
    }

    public var columnWidth: CGFloat {
        let columns = CGFloat(dataSource?.columnCount ?? 1)
        let visible = visibleWidth / columns
        if wrapsLines { return visible }
        return columns == 1 ? max(visible, contentColumnWidth) : visible
    }

    public func reloadData() {
        clearCache()
        laidOutRoom = room
        if let room, let scroll = enclosingScrollView {
            setFrameSize(fitted(to: room, in: scroll))
        } else {
            paneInScrollView = nil
            setFrameSize(laidOut())
        }
        accessibilityRows = [:]
        needsDisplay = true
    }

    /// Lays the lines out for `visibleWidth` and returns the size they take.
    private func laidOut() -> NSSize {
        let rows = CGFloat(dataSource?.rowCount ?? 0)
        let columns = CGFloat(dataSource?.columnCount ?? 1)
        let pane = visibleWidth
        // Side by side scrolls sideways too (0.0.4: long lines were cut off): the document is wider by how much the
        // longest line overflows its half; the halves scroll together.
        let overflow = columns > 1 && !wrapsLines ? max(0, contentColumnWidth - pane / columns) : 0
        horizontalOverflow = overflow
        rebuildRowOffsets()
        return NSSize(
            width: columns == 1 ? columnWidth : pane + overflow, height: rowOffsets?.last ?? rows * rowHeight)
    }

    /// Lays the lines out for `room`, gives the scroll view the bars they need and returns the document's size,
    /// which is never smaller than the room.
    ///
    /// A bar in one direction takes room from the other. A scroll view that hides its bars by itself decides this
    /// with the bars of the previous lines on screen, and by fractions of a pixel: short diffs had both bars.
    private func fitted(to room: Room, in scroll: NSScrollView) -> NSSize {
        var height = room.size.height
        var hasVerticalBar = CGFloat(dataSource?.rowCount ?? 0) * rowHeight > height
        func layOut() -> NSSize {
            paneInScrollView = room.size.width - (hasVerticalBar ? room.scrollBar : 0)
            return laidOut()
        }
        var size = layOut()
        var hasHorizontalBar = size.width > visibleWidth
        if hasHorizontalBar { height -= room.scrollBar }
        if !hasVerticalBar, size.height > height {
            hasVerticalBar = true
            size = layOut()
            hasHorizontalBar = size.width > visibleWidth
        }
        if scroll.hasVerticalScroller != hasVerticalBar { scroll.hasVerticalScroller = hasVerticalBar }
        if scroll.hasHorizontalScroller != hasHorizontalBar { scroll.hasHorizontalScroller = hasHorizontalBar }
        // The bars start on a whole pixel, which moves the edge beside them by a fraction.
        let insets = scroll.contentInsets
        let shown = NSSize(
            width: scroll.contentSize.width - insets.left - insets.right,
            height: scroll.contentSize.height - insets.top - insets.bottom)
        if let pane = paneInScrollView, pane != shown.width, abs(pane - shown.width) < 1 {
            paneInScrollView = shown.width
            size = laidOut()
        }
        return NSSize(width: size.width, height: max(size.height, shown.height))
    }

    // MARK: Wrapping

    /// Visual lines a text of `length` display characters takes at `capacity` characters per line.
    static func lineCount(length: Int, capacity: Int) -> Int {
        capacity <= 0 ? 1 : max(1, (length + capacity - 1) / capacity)
    }

    /// The part of a line that is laid out (see `maxRenderedCharacters`).
    private func renderedText(_ text: String) -> String {
        let string = text as NSString
        guard string.length > Self.maxRenderedCharacters else { return text }
        return string.substring(to: string.rangeOfComposedCharacterSequence(at: Self.maxRenderedCharacters).location)
    }

    /// UTF-16 length of `displayText(text)` without building it.
    func displayLength(_ text: String) -> Int {
        var column = 0
        var length = 0
        for scalar in text.unicodeScalars {
            if scalar == "\t" {
                let spaces = tabWidth - column % tabWidth
                column += spaces
                length += spaces
            } else {
                column += 1
                length += scalar.value > 0xFFFF ? 2 : 1
            }
        }
        return length
    }

    /// Row tops for the current width. Asked only when wrapping is on and some line is longer than the pane:
    /// every row's text is measured once here (a character count, no layout).
    private func rebuildRowOffsets() {
        rowOffsets = nil
        wrapCapacity = Int.max
        guard wrapsLines, let source = dataSource, source.rowCount > 0 else { return }
        let columns = CGFloat(source.columnCount)
        let textWidth = visibleWidth / columns - gutterWidth - Space.s5
        let capacity = max(20, Int(textWidth / max(1, characterWidth)))
        wrapCapacity = capacity
        guard source.maxColumnCharacters > capacity else { return }
        var offsets = [CGFloat](repeating: 0, count: source.rowCount + 1)
        var y: CGFloat = 0
        for row in 0..<source.rowCount {
            offsets[row] = y
            var lines = 1
            for column in 0..<source.columnCount {
                let cell = source.cell(row: row, column: column)
                if cell.isFullWidth { break }
                if cell.kind == .filler { continue }
                lines = max(
                    lines, Self.lineCount(length: displayLength(renderedText(cell.text)), capacity: capacity))
            }
            y += CGFloat(lines) * rowHeight
        }
        offsets[source.rowCount] = y
        rowOffsets = offsets
    }

    /// The row whose band contains `y`, clamped to the first and last row.
    private func rowIndex(atY y: CGFloat) -> Int {
        let count = dataSource?.rowCount ?? 0
        guard count > 0 else { return 0 }
        guard let offsets = rowOffsets else { return min(count - 1, max(0, Int(y / rowHeight))) }
        var low = 0
        var high = count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if offsets[mid] <= y { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// Rows that intersect `rect` (document coordinates).
    public func rows(in rect: NSRect) -> Range<Int> {
        guard let count = dataSource?.rowCount, count > 0, rect.maxY > 0 else { return 0..<0 }
        let first = rowIndex(atY: max(0, rect.minY))
        let last = rowIndex(atY: max(0, rect.maxY - 0.01))
        return first..<(last + 1)
    }

    /// Redraws rows whose selection/highlight changed (text cache kept).
    public func refreshRows() { needsDisplay = true }

    public func invalidateText() {
        clearCache()
        needsDisplay = true
    }

    private func clearCache(releasingStorage: Bool = false) {
        generation &+= 1
        cache.removeAll(keepingCapacity: !releasingStorage)
        cacheOrder.removeAll(keepingCapacity: !releasingStorage)
    }

    public func rowRect(_ row: Int) -> NSRect {
        guard let offsets = rowOffsets, row >= 0, row + 1 < offsets.count else {
            return NSRect(x: 0, y: CGFloat(row) * rowHeight, width: bounds.width, height: rowHeight)
        }
        return NSRect(x: 0, y: offsets[row], width: bounds.width, height: offsets[row + 1] - offsets[row])
    }

    public func row(at point: NSPoint) -> Int? {
        guard let count = dataSource?.rowCount, count > 0 else { return nil }
        guard point.y >= 0, point.y < (rowOffsets?.last ?? CGFloat(count) * rowHeight) else { return nil }
        return rowIndex(atY: point.y)
    }

    public func column(at point: NSPoint) -> Int {
        let columns = dataSource?.columnCount ?? 1
        guard columns > 1 else { return 0 }
        let x = point.x - paneOriginX
        return min(columns - 1, max(0, Int(x / (paneWidth / CGFloat(columns)))))
    }

    /// Side by side: the halves are laid out over the visible part of the document (they scroll their text, not
    /// themselves). Otherwise the whole document.
    private var paneOriginX: CGFloat { (dataSource?.columnCount ?? 1) > 1 ? max(0, visibleRect.minX) : 0 }
    private var paneWidth: CGFloat {
        (dataSource?.columnCount ?? 1) > 1 ? bounds.width - horizontalOverflow : bounds.width
    }

    /// Scrolls so `row` is visible (centred when `center`).
    public func scrollToRow(_ row: Int, center: Bool = false) {
        var rect = rowRect(row)
        // Keep the sideways position: the row's own rect spans the whole document width.
        rect.origin.x = visibleRect.minX
        rect.size.width = max(1, visibleRect.width)
        if center, let visible = enclosingScrollView?.documentVisibleRect {
            rect = rect.insetBy(dx: 0, dy: -(visible.height - rowHeight) / 2)
        }
        scrollToVisible(rect)
    }

    // MARK: Drawing

    public override func draw(_ dirtyRect: NSRect) {
        ColorToken.surfaceCanvas.nsColor.setFill()
        dirtyRect.fill()
        guard let source = dataSource, source.rowCount > 0, let context = NSGraphicsContext.current?.cgContext else {
            return
        }
        let visible = rows(in: dirtyRect)
        guard !visible.isEmpty else { return }
        let columns = source.columnCount
        let originX = paneOriginX
        let paneWidth = paneWidth
        let columnWidth = paneWidth / CGFloat(columns)
        // Side by side: the text scrolls inside each half by the clip view's x.
        let shift = columns > 1 ? originX : 0
        drawnOriginX = originX
        for row in visible {
            let band = rowRect(row)
            let y = band.minY
            let rowHeight = band.height
            for column in 0..<columns {
                let cell = source.cell(row: row, column: column)
                if cell.isFullWidth, column > 0 { continue }
                let width = cell.isFullWidth ? paneWidth : columnWidth
                let rect = NSRect(x: originX + CGFloat(column) * columnWidth, y: y, width: width, height: rowHeight)
                guard rect.intersects(dirtyRect) else { continue }
                drawCell(cell, row: row, column: column, in: rect, shift: shift, source: source, context: context)
                if cell.isFullWidth { break }
            }
            if columns > 1 {
                ColorToken.borderSubtle.nsColor.setFill()
                let line = pixelAligned(Border.hairline)
                NSRect(x: originX + columnWidth - line, y: y, width: line, height: rowHeight).fill()
            }
        }
    }

    private func background(for kind: CodeCell.Kind) -> NSColor? {
        switch kind {
        case .added: ColorToken.diffAddBackground.nsColor
        case .deleted: ColorToken.diffDeleteBackground.nsColor
        case .filler: ColorToken.surfaceSunken.nsColor
        case .hunk, .gap, .file: ColorToken.surfaceSunken.nsColor
        case .conflict, .marker: ColorToken.conflictBackground.nsColor
        case .resolved: ColorToken.resolvedBackground.nsColor
        case .context: nil
        }
    }

    private func drawCell(
        _ cell: CodeCell, row: Int, column: Int, in rect: NSRect, shift: CGFloat, source: any CodeLinesDataSource,
        context: CGContext
    ) {
        if let fill = background(for: cell.kind) {
            fill.setFill()
            rect.fill()
        }
        if source.isSelected(row: row, column: column) {
            NSColor.selectedContentBackgroundColor.withAlphaComponent(0.28).setFill()
            rect.fill()
            NSColor.controlAccentColor.setFill()
            NSRect(x: rect.minX, y: rect.minY, width: 2, height: rect.height).fill()
        }
        let gutter = gutterWidth
        if let drawLeadingGutter, leadingGutter > 0 {
            drawLeadingGutter(row, NSRect(x: rect.minX, y: rect.minY, width: leadingGutter, height: rect.height))
        }
        // Change bar at the gutter edge; with Differentiate Without Color, a +/− glyph instead (design §3.6).
        if cell.kind == .added || cell.kind == .deleted {
            let mark = (cell.kind == .added ? ColorToken.diffAddMark : ColorToken.diffDeleteMark).nsColor
            if NSWorkspace.shared.accessibilityDisplayShouldDifferentiateWithoutColor {
                let glyph = CTLineCreateWithAttributedString(
                    NSAttributedString(
                        string: cell.kind == .added ? "+" : "−",
                        attributes: [.font: font, .foregroundColor: mark]))
                let context = NSGraphicsContext.current?.cgContext
                let baseline = rect.minY + (rowHeight - (font.ascender - font.descender)) / 2 + font.ascender
                context?.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                context?.textPosition = CGPoint(x: rect.minX + gutter - Space.s3 - characterWidth, y: baseline)
                if let context { CTLineDraw(glyph, context) }
            } else {
                mark.setFill()
                NSRect(x: rect.minX + gutter - Space.s3, y: rect.minY, width: 3, height: rect.height).fill()
            }
        } else if cell.kind == .conflict || cell.kind == .marker || cell.kind == .resolved {
            (cell.kind == .resolved ? ColorToken.accentBase : ColorToken.conflictMark).nsColor.setFill()
            NSRect(x: rect.minX + gutter - Space.s3, y: rect.minY, width: 3, height: rect.height).fill()
        }
        let baseline = rect.minY + (rowHeight - (font.ascender - font.descender)) / 2 + font.ascender
        if !cell.isFullWidth {
            let digits = max(3, String(source.maxLineNumber).count)
            let numberWidth = CGFloat(digits) * characterWidth
            var x = rect.minX + leadingGutter + Space.s3
            let numbers: [Int?] =
                source.lineNumberColumns == 2 ? [cell.oldNumber, cell.newNumber] : [cell.oldNumber ?? cell.newNumber]
            for number in numbers {
                if let number {
                    let text = String(number)
                    let line = makeLine(text, color: ColorToken.textTertiary.nsColor)
                    drawLine(
                        line, at: NSPoint(x: x + numberWidth - CGFloat(text.count) * characterWidth, y: baseline),
                        context: context)
                }
                x += numberWidth + Space.s4
            }
        }
        // Text. Side by side it scrolls by `shift` under the fixed gutter, clipped to the text area.
        let textStart = cell.isFullWidth ? rect.minX + Space.s5 : rect.minX + gutter
        let textX = cell.isFullWidth ? textStart : textStart - shift
        let textClip = NSRect(x: textStart, y: rect.minY, width: max(0, rect.maxX - textStart), height: rect.height)
        let key = CacheKey(row: row, column: column, generation: generation)
        let rendered: RenderedCell
        if let cached = cache[key] {
            rendered = cached
        } else {
            rendered = makeTextLines(cell, row: row, column: column, source: source)
            cache[key] = rendered
            cacheOrder.append(key)
            if cacheOrder.count > Self.cacheLimit {
                let drop = cacheOrder.prefix(Self.cacheLimit / 4)
                for old in drop { cache[old] = nil }
                cacheOrder.removeFirst(drop.count)
            }
        }
        let lines = rendered.lines
        context.saveGState()
        context.clip(to: textClip)
        // Word-level changes, then search highlights, under the text on the visual line that holds them.
        // (Not CoreText's background attribute: in this flipped view it paints below the baseline, a line low.)
        if !rendered.emphasis.isEmpty {
            (cell.kind == .added ? ColorToken.diffAddMark : ColorToken.diffDeleteMark).nsColor
                .withAlphaComponent(0.28).setFill()
            fillRanges(rendered.emphasis, lines: lines, x: textX, top: rect.minY)
        }
        let (ranges, current) = source.highlights(row: row, column: column)
        if !ranges.isEmpty {
            for range in ranges {
                (range == current ? NSColor.findHighlightColor : NSColor.findHighlightColor.withAlphaComponent(0.35))
                    .setFill()
                fillRanges([range], lines: lines, x: textX, top: rect.minY)
            }
        }
        for (index, line) in lines.enumerated() {
            drawLine(line, at: NSPoint(x: textX, y: baseline + CGFloat(index) * rowHeight), context: context)
        }
        context.restoreGState()
    }

    /// Fills `ranges` (UTF-16 in the laid-out string) with the current colour, one rectangle per visual line.
    private func fillRanges(_ ranges: [NSRange], lines: [CTLine], x: CGFloat, top: CGFloat) {
        for (index, line) in lines.enumerated() {
            let span = CTLineGetStringRange(line)
            let lineRange = NSRange(location: span.location, length: span.length)
            let lineTop = top + CGFloat(index) * rowHeight
            for range in ranges {
                let part = NSIntersectionRange(range, lineRange)
                guard part.length > 0 else { continue }
                let start = CTLineGetOffsetForStringIndex(line, part.location, nil)
                let end = CTLineGetOffsetForStringIndex(line, part.location + part.length, nil)
                NSRect(x: x + start, y: lineTop + 1, width: max(2, end - start), height: rowHeight - 2).fill()
            }
        }
    }

    private func drawLine(_ line: CTLine, at point: NSPoint, context: CGContext) {
        context.saveGState()
        // Flipped view: flip the text matrix so glyphs are upright.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: point.x, y: point.y)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private func makeLine(_ text: String, color: NSColor) -> CTLine {
        CTLineCreateWithAttributedString(
            NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
    }

    /// Display text: tabs expanded to the next stop (whitespace marks optional); control characters as
    /// `␀`-style pictures so nothing invisible hides in a line.
    func displayText(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf16.count)
        var column = 0
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\t":
                let spaces = tabWidth - column % tabWidth
                out +=
                    showsWhitespace
                    ? "→" + String(repeating: " ", count: max(0, spaces - 1)) : String(repeating: " ", count: spaces)
                column += spaces
            case " ":
                out += showsWhitespace ? "·" : " "
                column += 1
            case "\u{0}"..."\u{8}", "\u{B}"..."\u{1F}", "\u{7F}":
                out.unicodeScalars.append(Unicode.Scalar(0x2400 + (scalar.value == 0x7F ? 0x21 : scalar.value)) ?? "?")
                column += 1
            default:
                out.unicodeScalars.append(scalar)
                column += 1
            }
        }
        return out
    }

    /// Maps a UTF-16 range in the original text to the display text (tabs widen). Identity without tabs.
    func displayRange(_ range: NSRange, in text: String) -> NSRange {
        guard text.contains("\t") else { return range }
        var mapping: [Int] = []
        var column = 0
        for unit in text.utf16 {
            mapping.append(column)
            column += unit == 9 ? tabWidth - column % tabWidth : 1
        }
        mapping.append(column)
        let start = mapping[min(range.location, mapping.count - 1)]
        let end = mapping[min(range.location + range.length, mapping.count - 1)]
        return NSRange(location: start, length: end - start)
    }

    private func makeTextLines(_ cell: CodeCell, row: Int, column: Int, source: any CodeLinesDataSource) -> RenderedCell
    {
        let fullLength = (cell.text as NSString).length
        let text = renderedText(cell.text)
        let display = displayText(text)
        let attributed = NSMutableAttributedString(
            string: display,
            attributes: [
                .font: font,
                .foregroundColor: cell.isFullWidth ? ColorToken.textSecondary.nsColor : ColorToken.textPrimary.nsColor,
            ])
        let length = (display as NSString).length
        for (range, color) in source.syntax(row: row, column: column)
        where NSMaxRange(range) <= (text as NSString).length {
            let mapped = displayRange(range, in: text)
            if NSMaxRange(mapped) <= length { attributed.addAttribute(.foregroundColor, value: color, range: mapped) }
        }
        var emphasis: [NSRange] = []
        for range in source.emphasis(row: row, column: column) where NSMaxRange(range) <= (text as NSString).length {
            let mapped = displayRange(range, in: text)
            if NSMaxRange(mapped) <= length, mapped.length > 0 { emphasis.append(mapped) }
        }
        if showsWhitespace {
            for (index, unit) in display.utf16.enumerated() where unit == 0xB7 || unit == 0x2192 {
                attributed.addAttribute(
                    .foregroundColor, value: ColorToken.textDisabled.nsColor, range: NSRange(location: index, length: 1)
                )
            }
        }
        if text.utf16.count < fullLength {
            let hidden = fullLength - (text as NSString).length
            attributed.append(
                NSAttributedString(
                    string: "  … +\(hidden.formatted()) characters not shown",
                    attributes: [.font: TypeToken.caption.nsFont, .foregroundColor: ColorToken.textTertiary.nsColor]))
        }
        if let note = cell.note {
            attributed.append(
                NSAttributedString(
                    string: "  " + note,
                    attributes: [.font: TypeToken.caption.nsFont, .foregroundColor: ColorToken.textTertiary.nsColor]))
        }
        // Wrapped: break the display text every `wrapCapacity` characters (never inside a composed character);
        // notes stay on the last visual line. The count matches `rebuildRowOffsets`.
        let capacity = wrapCapacity
        guard rowOffsets != nil, !cell.isFullWidth, length > capacity else {
            return RenderedCell(lines: [CTLineCreateWithAttributedString(attributed)], emphasis: emphasis)
        }
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        let count = Self.lineCount(length: length, capacity: capacity)
        var lines: [CTLine] = []
        var start = 0
        for index in 0..<count {
            var end = attributed.length
            if index < count - 1 {
                end = (display as NSString).rangeOfComposedCharacterSequence(at: (index + 1) * capacity).location
                end = max(end, start + 1)
            }
            lines.append(CTTypesetterCreateLine(typesetter, CFRange(location: start, length: end - start)))
            start = end
        }
        return RenderedCell(lines: lines, emphasis: emphasis)
    }

    // MARK: Input

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        guard let row = row(at: point) else { return }
        if leadingGutter > 0, point.x < leadingGutter, let onGutterClick {
            onGutterClick(row)
            return
        }
        delegate?.codeLines(self, clickedRow: row, column: column(at: point), modifiers: event.modifierFlags)
    }

    public override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        autoscroll(with: event)
        guard let row = row(at: point) else { return }
        delegate?.codeLines(self, draggedTo: row, column: column(at: point))
    }

    public override func keyDown(with event: NSEvent) {
        if delegate?.codeLines(self, keyDown: event) == true { return }
        super.keyDown(with: event)
    }

    @objc public func copy(_ sender: Any?) {
        guard let text = delegate?.codeLinesCopyText(self) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if toolTipProvider != nil {
            removeAllToolTips()
            addToolTip(bounds, owner: self, userData: nil)
        }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidateText()
    }

    // MARK: Accessibility (visible rows only)

    public override func accessibilityChildren() -> [Any]? {
        guard let source = dataSource, source.rowCount > 0, let visible = enclosingScrollView?.documentVisibleRect
        else {
            return []
        }
        let range = rows(in: visible)
        guard !range.isEmpty else { return [] }
        let result = range.map { accessibilityElement(forRow: $0) }
        if accessibilityRows.count > 400 {
            accessibilityRows = accessibilityRows.filter { range.contains($0.key) }
        }
        return result
    }

    /// One element per row: hunk and file rows are headings (VoiceOver's heading navigation and the Hunks
    /// rotor), changed lines carry the line actions.
    func accessibilityElement(forRow row: Int) -> CodeRowElement {
        let element = accessibilityRows[row] ?? CodeRowElement()
        let kind = dataSource?.cell(row: row, column: 0).kind
        if kind == .hunk || kind == .file {
            element.setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading"))
            element.setAccessibilityRoleDescription("heading")
        } else {
            element.setAccessibilityRole(.row)
        }
        element.setAccessibilityParent(self)
        element.setAccessibilityIdentifier("row-\(row)")
        element.setAccessibilityLabel(delegate?.codeLines(self, accessibilityLabelFor: row) ?? "")
        element.setAccessibilityFrameInParentSpace(rowRect(row))
        element.setAccessibilitySelected(dataSource?.isSelected(row: row, column: 0) ?? false)
        element.setAccessibilityCustomActions(delegate?.codeLines(self, accessibilityActionsFor: row) ?? [])
        accessibilityRows[row] = element
        return element
    }

    // MARK: Rotors (Changes, Hunks)

    public override func accessibilityCustomRotors() -> [NSAccessibilityCustomRotor] {
        guard dataSource != nil else { return [] }
        return [
            NSAccessibilityCustomRotor(label: "Changes", itemSearchDelegate: self),
            NSAccessibilityCustomRotor(label: "Hunks", itemSearchDelegate: self),
        ]
    }

    /// Next row (in `forward` direction from `row`) that starts a change block or is a hunk header.
    func rotorTarget(_ label: String, from row: Int?, forward: Bool) -> Int? {
        guard let source = dataSource, source.rowCount > 0 else { return nil }
        func isChange(_ r: Int) -> Bool {
            (0..<source.columnCount).contains { [.added, .deleted].contains(source.cell(row: r, column: $0).kind) }
        }
        func matches(_ r: Int) -> Bool {
            label == "Hunks"
                ? source.cell(row: r, column: 0).kind == .hunk : isChange(r) && (r == 0 || !isChange(r - 1))
        }
        var r = row.map { forward ? $0 + 1 : $0 - 1 } ?? (forward ? 0 : source.rowCount - 1)
        while r >= 0, r < source.rowCount {
            if matches(r) { return r }
            r += forward ? 1 : -1
        }
        return nil
    }
}

/// A row's accessibility element (also a rotor result target).
public final class CodeRowElement: NSAccessibilityElement, NSAccessibilityElementProtocol {
    public override func accessibilityIdentifier() -> String { super.accessibilityIdentifier() ?? "" }
}

extension CodeLinesView: @MainActor NSAccessibilityCustomRotorItemSearchDelegate {
    public func rotor(
        _ rotor: NSAccessibilityCustomRotor, resultFor searchParameters: NSAccessibilityCustomRotor.SearchParameters
    ) -> NSAccessibilityCustomRotor.ItemResult? {
        let current = (searchParameters.currentItem?.targetElement as? CodeRowElement)?
            .accessibilityIdentifier().dropFirst(4).description
        let currentRow = current.flatMap { Int($0) }
        let forward = searchParameters.searchDirection == .next
        guard let row = rotorTarget(rotor.label, from: currentRow, forward: forward) else { return nil }
        scrollToRow(row, center: true)
        return NSAccessibilityCustomRotor.ItemResult(targetElement: accessibilityElement(forRow: row))
    }
}

extension CodeLinesView: NSViewToolTipOwner {
    public func view(
        _ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?
    ) -> String {
        guard let row = row(at: point) else { return "" }
        return toolTipProvider?(row) ?? ""
    }
}
