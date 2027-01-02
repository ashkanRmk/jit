import AppKit
import DesignSystem
import GitCore

/// Shared, per-appearance drawing state for every graph cell (resolved once, not per draw).
@MainActor final class GraphStyle {
    var metrics: GraphMetrics {
        didSet { avatars.removeAll() }
    }
    let colors = GraphColorTable()
    private(set) var subjectFont = GraphTypography.subject
    private(set) var pillFont = GraphTypography.pill
    private(set) var pillBoldFont = GraphTypography.pillEmphasized
    private(set) var secondaryFont = GraphTypography.secondary
    private(set) var monoFont = GraphTypography.mono
    var reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

    /// Rendered avatar nodes, blitted per draw (no text layout per row, P2.13).
    struct AvatarKey: Hashable {
        let initials: String
        let authorSlot: Int
        let laneSlot: UInt8
        let diameter: CGFloat
        let ring: CGFloat
        /// Device pixels per point, the workspace zoom included.
        let scale: CGFloat
        /// The author's picture, when one is known (identity only: a new picture is a new key).
        var photo: ObjectIdentifier?
    }
    /// Looks up an author's picture by email (`AvatarStore`); `nil` keeps initials.
    var photo: ((String) -> CGImage?)?
    private var avatars: [AvatarKey: CGImage] = [:]
    private var symbols: [String: NSImage] = [:]
    static let maxCachedAvatars = CacheLimits.graphAvatars

    init(density: Density) {
        metrics = .forDensity(density)
    }

    func update(appearance: NSAppearance) -> Bool {
        let changed = colors.update(for: appearance)
        if changed {
            avatars.removeAll()
            symbols.removeAll()
        }
        return changed
    }

    var cachedAvatarCount: Int { avatars.count }

    /// The avatar node image for `key`, rendered once per appearance.
    func avatar(_ key: AvatarKey, photo: CGImage? = nil) -> CGImage? {
        if let image = avatars[key] { return image }
        if avatars.count >= Self.maxCachedAvatars { avatars.removeAll(keepingCapacity: true) }
        let image = renderAvatar(key, photo: photo)
        avatars[key] = image
        return image
    }

    private func renderAvatar(_ key: AvatarKey, photo: CGImage?) -> CGImage? {
        // `diameter` is a whole number of device pixels (`GraphPixels`); `scale` includes the workspace zoom.
        let pixels = Int((key.diameter * key.scale).rounded())
        guard pixels > 0,
            let context = CGContext(
                data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: key.scale, y: key.scale)
        let diameter = key.diameter
        let rect = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        let ring = key.ring
        let author = colors.lanes.isEmpty ? CGColor.black : colors.lanes[key.authorSlot % colors.lanes.count]
        // Opaque disc (edges never show through), author tint, then the lane ring.
        context.setFillColor(colors.canvas)
        context.fillEllipse(in: rect)
        if let photo {
            // The picture fills the disc inside the lane ring.
            context.saveGState()
            context.addEllipse(in: rect.insetBy(dx: ring / 2, dy: ring / 2))
            context.clip()
            context.interpolationQuality = .high
            context.draw(photo, in: rect)
            context.restoreGState()
            context.setStrokeColor(colors.lane(key.laneSlot))
            context.setLineWidth(ring)
            context.strokeEllipse(in: rect.insetBy(dx: ring / 2, dy: ring / 2))
            return context.makeImage()
        }
        context.setFillColor(author.copy(alpha: colors.variant.isDark ? 0.32 : 0.22) ?? author)
        context.fillEllipse(in: rect.insetBy(dx: ring, dy: ring))
        context.setStrokeColor(colors.lane(key.laneSlot))
        context.setLineWidth(ring)
        context.strokeEllipse(in: rect.insetBy(dx: ring / 2, dy: ring / 2))
        let font = GraphTypography.nodeInitials(diameter: diameter)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor(cgColor: author) ?? colors.textSecondary,
        ]
        let text = key.initials as NSString
        let width = text.size(withAttributes: attributes).width
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        // Unflipped: the draw point is the line's bottom-left; centre the cap height on the disc.
        let baseline = (diameter - font.capHeight) / 2
        text.draw(at: NSPoint(x: (diameter - width) / 2, y: baseline + font.descender), withAttributes: attributes)
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    /// An SF Symbol tinted once per appearance (pill glyphs).
    func symbol(_ name: String, color: NSColor, slot: Int, pointSize: CGFloat, weight: NSFont.Weight) -> NSImage? {
        let key = "\(name)|\(slot)|\(pointSize)"
        if let image = symbols[key] { return image }
        guard
            let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: pointSize, weight: weight))
        else { return nil }
        let tinted = image.tinted(color)
        symbols[key] = tinted
        return tinted
    }
}

/// Per-row decoration for a commit node.
struct NodeDecor: Equatable {
    var initials = ""
    var email = ""
    var avatarSlot = 0
    /// Shown when the pointer rests on the node.
    var toolTip = ""
    /// The row has ref labels: a connector runs from the ref column to the node.
    var hasRefs = false
    var wipConnection: EdgeSegment?
    var dimmed = false
    var isRecoveryTip = false
    var isStash = false
}

/// What a graph cell draws for one row.
enum GraphCellContent {
    case commit(CommitRow, NodeDecor)
    /// The working-directory row: dotted node and connection to HEAD.
    case wip(lane: Int, color: UInt8)
    /// "Show only matches": topology is meaningless, a node on lane 0 only.
    case flat(isMerge: Bool, color: UInt8, NodeDecor)
    case empty
}

/// Draws one row's lanes and node with Core Graphics (P2.13). Fully determined by its row, so rows are
/// reusable and drawable in isolation. Decorative for accessibility (the row carries the label).
class GraphDrawingCellView: PixelAlignedView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }
}

final class GraphCellView: GraphDrawingCellView {
    var style: GraphStyle?
    var content: GraphCellContent = .empty {
        didSet {
            needsDisplay = true
            updateNodeToolTip()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateNodeToolTip()
    }

    /// The node (avatar or merge dot) answers with the author; the rest of the cell has no tooltip.
    private func updateNodeToolTip() {
        guard let style else { return }
        var lane = 0
        var text = ""
        switch content {
        case .commit(let row, let decor):
            lane = Int(row.nodeLane)
            text = decor.toolTip
        case .flat(_, _, let decor):
            text = decor.toolTip
        case .wip, .empty:
            break
        }
        let diameter = style.metrics.nodeDiameter + 4
        let rect =
            text.isEmpty
            ? NSRect.zero
            : NSRect(
                x: style.metrics.laneX(lane) - diameter / 2, y: (bounds.height - diameter) / 2, width: diameter,
                height: diameter
            ).intersection(bounds)
        nodeToolTip = text
        // The text is asked for when the tooltip shows; the tracking rect changes only when the node moves.
        guard rect != nodeToolTipRect else { return }
        removeAllToolTips()
        nodeToolTipRect = rect
        if !rect.isEmpty { addToolTip(rect, owner: self, userData: nil) }
    }
    private var nodeToolTip = ""
    private var nodeToolTipRect = NSRect.zero

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var wantsUpdateLayer: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)
        layerContentsRedrawPolicy = .duringViewResize
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        let started = GraphBenchmark.drawSamples == nil ? nil : ContinuousClock.now
        defer {
            if let started { GraphBenchmark.drawSamples?.append(GraphBenchmark.ms(ContinuousClock.now - started)) }
        }
        guard let style, let context = NSGraphicsContext.current?.cgContext else { return }
        let metrics = style.metrics
        let colors = style.colors
        let height = bounds.height
        let pixels = GraphPixels(metrics, height: height, scale: window == nil ? 2 : devicePixelsPerPoint)
        let mid = pixels.mid
        context.setLineCap(.butt)
        context.setLineJoin(.round)

        func x(_ lane: Int) -> CGFloat {
            pixels.center(metrics.laneX(lane))
        }
        func alpha(_ lane: Int) -> CGFloat { lane >= metrics.maxVisibleLanes ? 0.5 : 1 }
        func drawEdge(_ segment: EdgeSegment, dotted: Bool = false, dashed: Bool = false) {
            let from = Int(segment.fromLane)
            let to = Int(segment.toLane)
            let color = colors.lane(segment.color)
            context.setStrokeColor(color.copy(alpha: alpha(max(from, to))) ?? color)
            context.setLineWidth(pixels.edgeWidth)
            context.setLineCap(dotted ? .round : .butt)
            context.setLineDash(phase: 0, lengths: dotted ? Self.dotSpacing : dashed ? GraphMetrics.recoveryDash : [])
            context.addPath(
                GraphEdgeGeometry.path(x0: x(from), x1: x(to), half: segment.half, mid: mid, height: height))
            context.strokePath()
        }

        switch content {
        case .empty:
            return
        case .flat(let isMerge, let color, let decor):
            drawNode(
                context, lane: 0, x: x(0), color: color, isMerge: isMerge, decor: decor, pixels: pixels, style: style)
        case .wip(let lane, let color):
            let cx = x(lane)
            let radius = pixels.nodeDiameter / 2
            drawBand(context, x: cx, color: color, hasRefs: false, pixels: pixels, style: style, showsBar: false)
            context.setStrokeColor(colors.lane(color))
            context.setLineWidth(pixels.edgeWidth)
            context.setLineCap(.round)
            context.setLineDash(phase: 0, lengths: Self.dotSpacing)
            context.move(to: CGPoint(x: cx, y: mid + radius))
            context.addLine(to: CGPoint(x: cx, y: height))
            context.strokePath()
            let ring = pixels.nodeRing
            let rect = CGRect(x: cx - radius, y: mid - radius, width: radius * 2, height: radius * 2)
            context.setFillColor(colors.canvas)
            context.fillEllipse(in: rect)
            context.setLineWidth(ring)
            context.strokeEllipse(in: rect.insetBy(dx: ring / 2, dy: ring / 2))
            context.setLineDash(phase: 0, lengths: [])
        case .commit(let row, let decor):
            if decor.dimmed { context.setAlpha(0.45) }
            let lane = Int(row.nodeLane)
            let cx = x(lane)
            drawBand(context, x: cx, color: row.nodeColor, hasRefs: decor.hasRefs, pixels: pixels, style: style)
            for segment in row.segments {
                drawEdge(
                    segment, dotted: segment.isStash,
                    dashed: decor.isRecoveryTip && (segment.fromLane == row.nodeLane || segment.toLane == row.nodeLane))
            }
            if let connection = decor.wipConnection { drawEdge(connection, dotted: true) }
            context.setLineDash(phase: 0, lengths: [])
            if lane >= metrics.maxVisibleLanes { context.setAlpha(decor.dimmed ? 0.25 : 0.5) }
            drawNode(
                context, lane: lane, x: cx, color: row.nodeColor, isMerge: row.isMerge, decor: decor, pixels: pixels,
                style: style, bandDrawn: true)
        }
    }

    private static let dotSpacing: [CGFloat] = [0, 4]

    /// Lane-tinted band from the node to the column's trailing edge, a trailing lane bar, and the connector
    /// from the ref column (drawn under the edges).
    private func drawBand(
        _ context: CGContext, x cx: CGFloat, color: UInt8, hasRefs: Bool, pixels: GraphPixels, style: GraphStyle,
        showsBar: Bool = true
    ) {
        let colors = style.colors
        let diameter = pixels.nodeDiameter
        let top = pixels.mid - diameter / 2
        let barWidth = max(pixels.hairline, pixels.snap(GraphMetrics.laneBarWidth))
        let barX = pixels.snap(bounds.width) - barWidth
        context.setFillColor(colors.laneFills[Int(color) % max(1, colors.laneFills.count)])
        context.fill(CGRect(x: cx, y: top, width: max(0, bounds.width - cx), height: diameter))
        if showsBar {
            context.setFillColor(colors.lane(color))
            context.fill(
                CGRect(x: barX, y: top, width: barWidth, height: diameter))
        }
        if hasRefs {
            context.setFillColor(colors.laneOutlines[Int(color) % max(1, colors.laneOutlines.count)])
            context.fill(pixels.connector(from: 0, to: cx))
        }
    }

    private func drawNode(
        _ context: CGContext, lane: Int, x cx: CGFloat, color: UInt8, isMerge: Bool, decor: NodeDecor,
        pixels: GraphPixels, style: GraphStyle, bandDrawn: Bool = false
    ) {
        let mid = pixels.mid
        let colors = style.colors
        if !bandDrawn {
            if decor.dimmed { context.setAlpha(0.45) }
            drawBand(context, x: cx, color: color, hasRefs: decor.hasRefs, pixels: pixels, style: style)
        }
        let diameter = pixels.nodeDiameter
        if decor.isStash {
            let tint = colors.lane(color)
            let rect = CGRect(x: cx - diameter / 2, y: mid - diameter / 2, width: diameter, height: diameter)
            let path = CGPath(roundedRect: rect.insetBy(dx: 1, dy: 1), cornerWidth: 3, cornerHeight: 3, transform: nil)
            context.setFillColor(colors.canvas)
            context.addPath(path)
            context.fillPath()
            context.setStrokeColor(tint)
            context.setLineWidth(pixels.nodeRing)
            context.setLineCap(.round)
            context.setLineDash(phase: 0, lengths: Self.dotSpacing)
            context.addPath(path)
            context.strokePath()
            if let image = style.symbol(
                "tray", color: NSColor(cgColor: tint) ?? colors.textPrimary, slot: Int(color),
                pointSize: diameter * 0.55, weight: .semibold)
            {
                image.draw(
                    in: NSRect(
                        x: cx - image.size.width / 2, y: mid - image.size.height / 2,
                        width: image.size.width, height: image.size.height),
                    from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            return
        }
        if isMerge {
            let radius = pixels.mergeDotDiameter / 2
            context.setFillColor(colors.lane(color))
            context.fillEllipse(in: CGRect(x: cx - radius, y: mid - radius, width: radius * 2, height: radius * 2))
            return
        }
        let photo = decor.email.isEmpty ? nil : style.photo?(decor.email)
        let key = GraphStyle.AvatarKey(
            initials: decor.initials, authorSlot: decor.avatarSlot, laneSlot: color, diameter: diameter,
            ring: pixels.nodeRing, scale: pixels.scale, photo: photo.map { ObjectIdentifier($0) })
        guard let image = style.avatar(key, photo: photo) else { return }
        let rect = CGRect(x: cx - diameter / 2, y: mid - diameter / 2, width: diameter, height: diameter)
        // The view is flipped; CGImages draw bottom-up.
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }
}

extension GraphCellView: @MainActor NSViewToolTipOwner {
    func view(
        _ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?
    )
        -> String
    { nodeToolTip }
}

/// The subject (and WIP counts / footer) and the row's age, drawn in one view.
final class SubjectCellView: GraphDrawingCellView {
    struct Content {
        var subject = ""
        var style: TextStyle = .normal
        var dimmed = false
        /// The age of this row and the ones below it ("7 hours ago"), set where it changes.
        var timeTag: String?
    }

    enum TextStyle { case normal, wip(changedFiles: Int), footer }

    var style: GraphStyle?
    var content = Content() {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)
        layerContentsRedrawPolicy = .duringViewResize
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        guard let style, let context = NSGraphicsContext.current?.cgContext else { return }
        let colors = style.colors
        drawTimeTag()
        if content.dimmed { context.setAlpha(0.45) }
        let x: CGFloat = Space.s3
        let font: NSFont
        let color: NSColor
        switch content.style {
        case .normal:
            font = style.subjectFont
            color = colors.textPrimary
        case .wip(let changedFiles):
            drawWIP(at: x, changedFiles: changedFiles, style: style)
            return
        case .footer:
            font = style.secondaryFont
            color = colors.textTertiary
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: color, .paragraphStyle: paragraph,
        ]
        (content.subject as NSString).draw(
            with: textRect(font), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }

    /// The message's line. It ends before the time tag, which is too tall to sit above it.
    func textRect(_ font: NSFont) -> NSRect {
        let lineHeight = ceil(font.ascender - font.descender)
        let end = (timeTagFrame?.minX ?? bounds.width) - Space.s2
        return NSRect(
            x: Space.s3, y: (bounds.height - lineHeight) / 2, width: max(0, end - Space.s3), height: lineHeight)
    }

    private static let timeTagAttributes: [NSAttributedString.Key: Any] = [
        .font: GraphTypography.timeTag, .foregroundColor: ColorToken.textSecondary.nsColor,
    ]

    /// Small and tight: the tag hangs from the row's top edge at the trailing end of the message column, so it never
    /// covers the columns after it.
    var timeTagFrame: NSRect? {
        guard let text = content.timeTag else { return nil }
        let font = GraphTypography.timeTag
        let width = ceil((text as NSString).size(withAttributes: Self.timeTagAttributes).width) + 2 * Space.s3
        return pixelAligned(
            NSRect(
                x: bounds.width - width - Space.s2, y: 0, width: width, height: ceil(font.ascender - font.descender)))
    }

    /// Decorative: the row's accessibility label carries the date.
    private func drawTimeTag() {
        guard let text = content.timeTag, let tag = timeTagFrame else { return }
        let line = pixelAligned(Border.hairline)
        let path = NSBezierPath(
            roundedRect: tag.insetBy(dx: line / 2, dy: line / 2), xRadius: Radius.xs, yRadius: Radius.xs)
        ColorToken.surfaceRaised.nsColor.setFill()
        path.fill()
        NSGraphicsContext.saveGraphicsState()
        // The row's own hairline is the tag's top edge.
        NSRect(x: 0, y: line, width: bounds.width, height: bounds.height).clip()
        ColorToken.borderSubtle.nsColor.setStroke()
        path.lineWidth = line
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let size = (text as NSString).size(withAttributes: Self.timeTagAttributes)
        (text as NSString).draw(
            at: NSPoint(x: tag.minX + Space.s3, y: tag.minY + (tag.height - ceil(size.height)) / 2),
            withAttributes: Self.timeTagAttributes)
    }

    private func drawWIP(at x: CGFloat, changedFiles: Int, style: GraphStyle) {
        let height = style.metrics.pillHeight
        let badge = pixelAligned(NSRect(x: x, y: (bounds.height - height) / 2, width: 88, height: height))
        let line = pixelAligned(Border.hairline)
        let shape = NSBezierPath(roundedRect: badge.insetBy(dx: line / 2, dy: line / 2), xRadius: 3, yRadius: 3)
        ColorToken.surfaceCanvas.nsColor.setFill()
        shape.fill()
        ColorToken.borderSubtle.nsColor.setStroke()
        shape.lineWidth = line
        shape.stroke()

        func draw(_ text: String, at x: CGFloat, font: NSFont, color: NSColor) {
            let textHeight = ceil(font.ascender - font.descender)
            (text as NSString).draw(
                at: NSPoint(x: x, y: (bounds.height - textHeight) / 2),
                withAttributes: [.font: font, .foregroundColor: color])
        }
        draw(content.subject, at: badge.minX + Space.s3, font: style.monoFont, color: style.colors.textSecondary)
        let countX = badge.maxX + Space.s4
        if let pencil = style.symbol(
            "pencil", color: ColorToken.statusWarning.nsColor, slot: 0, pointSize: 11, weight: .semibold)
        {
            pencil.draw(
                in: NSRect(
                    x: countX, y: (bounds.height - pencil.size.height) / 2, width: pencil.size.width,
                    height: pencil.size.height),
                from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        draw(changedFiles.formatted(), at: countX + 16, font: style.subjectFont, color: style.colors.textPrimary)
    }
}

/// The "Branch / Tag" column (P2.13): the row's first ref as a pill, `+N` for the rest, and a connector
/// towards the node. One view, no subview per pill (design §4.5). Hovering the cell shows every label in
/// full in `RefsHoverView`, which also owns the tooltips.
final class RefsCellView: GraphDrawingCellView {
    struct Content {
        var labels: [RefLabel] = []
        var labelColor: UInt8 = 0
        var dimmed = false
        /// The graph column is the next column: the connector runs to the trailing edge.
        var connects = true
        /// Related branch information on a hovered or selected row, after its actual refs.
        var ghost: RefLabel?
        var ghostStrength: CGFloat = 0
    }

    /// How strongly the ghost label shows on a hovered and on a selected row.
    static let ghostHovered: CGFloat = 0.4
    static let ghostSelected: CGFloat = 0.55

    var style: GraphStyle?
    var content = Content() {
        didSet { needsDisplay = true }
    }
    /// Where the pills were drawn in the last draw (`nil` label = the `+N` overflow pill).
    private(set) var pillFrames: [(RefLabel?, NSRect)] = []

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)
        layerContentsRedrawPolicy = .duringViewResize
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        pillFrames.removeAll(keepingCapacity: true)
        guard let style, let context = NSGraphicsContext.current?.cgContext else { return }
        let labels = content.labels + (content.ghost.map { [$0] } ?? [])
        guard let first = labels.first else { return }
        let metrics = style.metrics
        let colors = style.colors
        if content.dimmed { context.setAlpha(0.45) }
        let pixels = GraphPixels(metrics, height: bounds.height, scale: window == nil ? 2 : devicePixelsPerPoint)
        let slot = content.labelColor
        let painter = PillPainter(style: style, slot: slot)
        let leading = Space.s2
        var overflow: RefLabel?
        var overflowWidth: CGFloat = 0
        if labels.count > 1 {
            let more = RefLabel(kind: .tag, text: "+\(labels.count - 1)", fullName: nil)
            overflow = more
            overflowWidth = painter.width(more, neutral: true) + metrics.pillSpacing
        }
        // Keep a short stub of connector visible after the pills.
        let maxFirst = max(metrics.pillHeight, bounds.width - leading - overflowWidth - Space.s3)
        var x = leading
        context.saveGState()
        if content.labels.isEmpty, content.ghost != nil { context.setAlpha(content.ghostStrength) }
        let width = painter.draw(first, at: x, pixels: pixels, maxWidth: maxFirst, context: context)
        context.restoreGState()
        pillFrames.append(
            (first, NSRect(x: x, y: pixels.mid - pixels.pillHeight / 2, width: width, height: pixels.pillHeight)))
        x += width
        if let overflow {
            x += metrics.pillSpacing
            let moreWidth = painter.draw(
                overflow, at: x, pixels: pixels, maxWidth: overflowWidth, context: context, neutral: true)
            pillFrames.append(
                (nil, NSRect(x: x, y: pixels.mid - pixels.pillHeight / 2, width: moreWidth, height: pixels.pillHeight)))
            x += moreWidth
        }
        if content.connects, x < bounds.width {
            context.setFillColor(colors.laneOutlines[Int(slot) % max(1, colors.laneOutlines.count)])
            context.fill(pixels.connector(from: x, to: bounds.width))
        }
    }

    /// The label under a point (context menus on pills).
    func label(at point: NSPoint) -> (label: RefLabel?, isOverflow: Bool)? {
        for (label, frame) in pillFrames where frame.contains(point) {
            return (label, label == nil)
        }
        return nil
    }
}

/// A part of a drawn pill with its own tooltip (the location glyphs, the name).
struct PillRegion {
    let rect: NSRect
    let toolTip: String
}

/// Draws (or measures) one opaque tinted ref pill. Never glass (design §3.2). Where a branch lives is shown
/// with glyphs instead of text: a computer for a local branch, a cloud for a remote one, both when a local
/// branch and its upstream sit on the same commit.
@MainActor struct PillPainter {
    let style: GraphStyle
    let slot: UInt8

    static let localSymbol = "laptopcomputer"
    static let remoteSymbol = "cloud"

    private struct Glyph {
        var name: String
        var color: NSColor
        var width: CGFloat
        var neutral = false
        var toolTip: String?
    }

    private struct Layout {
        var text: String
        var font: NSFont
        var textColor: NSColor
        var fill: CGColor?
        var stroke: CGColor?
        var glyphs: [Glyph] = []
        var toolTip: String
    }

    private func layout(_ label: RefLabel, neutral: Bool, maxWidth: CGFloat? = nil) -> Layout {
        let colors = style.colors
        let laneText = NSColor(cgColor: colors.lane(slot)) ?? colors.textSecondary
        var result = Layout(
            text: label.text, font: style.pillFont, textColor: laneText,
            fill: colors.laneFills[Int(slot) % max(1, colors.laneFills.count)], stroke: nil, toolTip: label.text)
        let check = Glyph(name: "checkmark", color: laneText, width: 10, toolTip: "Checked out")
        let local = Glyph(name: Self.localSymbol, color: laneText, width: 13, toolTip: "Local branch \(label.text)")
        switch label.kind {
        case .current:
            result.font = style.pillBoldFont
            result.stroke = colors.laneOutlines[Int(slot) % max(1, colors.laneOutlines.count)]
            result.glyphs = [check, local]
            result.toolTip = "\(label.text) — current branch, local only"
        case .localWithUpstream(let remote, let isCurrent):
            if isCurrent {
                result.font = style.pillBoldFont
                result.stroke = colors.laneOutlines[Int(slot) % max(1, colors.laneOutlines.count)]
                result.glyphs = [check]
            }
            let upstream = label.upstream ?? "\(remote)/\(label.text)"
            result.glyphs += [
                local, Glyph(name: Self.remoteSymbol, color: laneText, width: 13, toolTip: upstream),
            ]
            result.toolTip = "\(label.text) — local and \(upstream)"
        case .local:
            result.glyphs = [local]
            result.toolTip = "\(label.text) — local only"
        case .historical:
            result.glyphs = [Glyph(name: "arrow.triangle.branch", color: laneText, width: 13, toolTip: nil)]
            result.toolTip = "\(label.text) — branch name recorded in merge history"
        case .remote:
            result.fill = nil
            result.stroke = colors.laneOutlines[Int(slot) % max(1, colors.laneOutlines.count)]
            result.textColor = colors.textSecondary
            if let slash = label.text.firstIndex(of: "/") {
                result.text = String(label.text[label.text.index(after: slash)...])
            }
            result.glyphs = [
                Glyph(
                    name: Self.remoteSymbol, color: colors.textSecondary, width: 13, neutral: true,
                    toolTip: label.text)
            ]
            result.toolTip = "\(label.text) — remote only"
        case .tag:
            result.fill = colors.neutralFill
            result.textColor = colors.textSecondary
            if !neutral {
                result.glyphs = [
                    Glyph(name: "tag", color: colors.textSecondary, width: 10, neutral: true, toolTip: nil)
                ]
            }
            result.toolTip = "Tag \(label.text)"
        case .detachedHead:
            result.fill = colors.neutralFill
            result.stroke = colors.warning
            result.textColor = colors.textPrimary
            result.toolTip = "HEAD is detached at this commit"
        }
        if neutral {
            result.fill = colors.neutralFill
            result.stroke = nil
            result.textColor = colors.textSecondary
            result.glyphs = []
        }
        if let maxWidth {
            let name = ceil((result.text as NSString).size(withAttributes: [.font: result.font]).width)
            let shortened = String(result.text.prefix(3)) + "…"
            let minimumName = min(name, ceil((shortened as NSString).size(withAttributes: [.font: result.font]).width))
            // A narrow pill keeps a readable name before location/checkmark icons. The hover expansion
            // still shows every glyph and its tooltip at the pill's natural width.
            while !result.glyphs.isEmpty,
                style.metrics.pillPadding * 2 + glyphsWidth(result) + minimumName > maxWidth
            {
                result.glyphs.removeLast()
            }
        }
        return result
    }

    private func glyphsWidth(_ layout: Layout) -> CGFloat {
        layout.glyphs.reduce(0) { $0 + $1.width + Space.s1 }
    }

    func width(_ label: RefLabel, neutral: Bool = false) -> CGFloat {
        let layout = layout(label, neutral: neutral)
        let text = ceil((layout.text as NSString).size(withAttributes: [.font: layout.font]).width)
        return style.metrics.pillPadding * 2 + glyphsWidth(layout) + text
    }

    /// The tooltip regions of `label` drawn at `x` with `width` (as returned by `draw`).
    func regions(_ label: RefLabel, at x: CGFloat, pixels: GraphPixels, width: CGFloat) -> [PillRegion] {
        let metrics = style.metrics
        let pillHeight = pixels.pillHeight
        let layout = layout(label, neutral: false, maxWidth: width)
        let top = pixels.mid - pillHeight / 2
        var result: [PillRegion] = []
        var glyphX = x + metrics.pillPadding
        var nameStart = x
        for (index, glyph) in layout.glyphs.enumerated() {
            let end = glyphX + glyph.width + Space.s1
            if let toolTip = glyph.toolTip {
                // The first glyph's region starts at the pill's edge so no sliver is left without a tooltip.
                let start = index == 0 ? x : glyphX
                result.append(
                    PillRegion(
                        rect: NSRect(x: start, y: top, width: end - start, height: pillHeight),
                        toolTip: toolTip))
                nameStart = end
            } else if index == 0 {
                nameStart = x
            }
            glyphX = end
        }
        if x + width > nameStart {
            result.append(
                PillRegion(
                    rect: NSRect(x: nameStart, y: top, width: x + width - nameStart, height: pillHeight),
                    toolTip: layout.toolTip))
        }
        let bounds = NSRect(x: x, y: top, width: max(0, width), height: pillHeight)
        return result.compactMap { region in
            let rect = region.rect.intersection(bounds)
            return rect.isEmpty ? nil : PillRegion(rect: rect, toolTip: region.toolTip)
        }
    }

    /// Draws `label` no wider than `maxWidth` (the name truncates in the middle); returns its width.
    func draw(
        _ label: RefLabel, at start: CGFloat, pixels: GraphPixels, maxWidth: CGFloat, context: CGContext,
        neutral: Bool = false
    ) -> CGFloat {
        let metrics = style.metrics
        let layout = layout(label, neutral: neutral, maxWidth: maxWidth)
        let glyphWidth = glyphsWidth(layout)
        let attributes: [NSAttributedString.Key: Any] = [.font: layout.font, .foregroundColor: layout.textColor]
        let measured = ceil((layout.text as NSString).size(withAttributes: attributes).width)
        let textWidth = max(0, min(measured, maxWidth - metrics.pillPadding * 2 - glyphWidth))
        let width = max(0, min(maxWidth, metrics.pillPadding * 2 + glyphWidth + textWidth))
        guard width > 0 else { return 0 }
        // The outline is on whole pixels; the text inside keeps the width it was measured with.
        let x = pixels.snap(start)
        let rect = CGRect(
            x: x, y: pixels.mid - pixels.pillHeight / 2, width: pixels.snap(start + width) - x,
            height: pixels.pillHeight)
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        let path = CGPath(roundedRect: rect, cornerWidth: Radius.xs, cornerHeight: Radius.xs, transform: nil)
        if let fill = layout.fill {
            context.setFillColor(fill)
            context.addPath(path)
            context.fillPath()
        }
        if let stroke = layout.stroke {
            context.setStrokeColor(stroke)
            let line = pixels.hairline
            context.setLineWidth(line)
            context.addPath(
                CGPath(
                    roundedRect: rect.insetBy(dx: line / 2, dy: line / 2), cornerWidth: Radius.xs,
                    cornerHeight: Radius.xs, transform: nil))
            context.strokePath()
        }
        var textX = rect.minX + metrics.pillPadding
        for glyph in layout.glyphs {
            let image = style.symbol(
                glyph.name, color: glyph.color, slot: glyph.neutral ? -1 : Int(slot), pointSize: 9,
                weight: glyph.name == "checkmark" ? .bold : .medium)
            if let image, image.size.width > 0 {
                // Symbols are not square: fit the glyph's width, keep the aspect ratio.
                let scale = min(glyph.width / image.size.width, (metrics.pillHeight - 6) / image.size.height)
                let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
                image.draw(
                    in: NSRect(
                        x: textX + (glyph.width - size.width) / 2, y: rect.midY - size.height / 2, width: size.width,
                        height: size.height))
            }
            textX += glyph.width + Space.s1
        }
        let lineHeight = ceil(layout.font.ascender - layout.font.descender)
        let textY = rect.midY - lineHeight / 2
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        var truncating = attributes
        truncating[.paragraphStyle] = paragraph
        (layout.text as NSString).draw(
            with: NSRect(x: textX, y: textY, width: textWidth, height: lineHeight), options: [.usesLineFragmentOrigin],
            attributes: truncating)
        return width
    }
}

/// Every ref label of the hovered row, in full (the cell shows one pill and `+N`). Sits over the row,
/// starting at the ref column and growing over the columns after it; opaque, so nothing shows through.
/// Owns the label tooltips. Mouse events go to the table underneath.
final class RefsHoverView: NSView {
    private(set) var row = -1
    private(set) var pillFrames: [(RefLabel, NSRect)] = []
    private var regions: [PillRegion] = []
    private var labels: [RefLabel] = []
    private var slot: UInt8 = 0
    private var isSelectedRow = false
    private var style: GraphStyle?
    private weak var table: NSTableView?
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = true
        layerContentsRedrawPolicy = .duringViewResize
        layer?.isOpaque = true
        setAccessibilityElement(false)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The width that shows every label in full.
    static func naturalWidth(_ labels: [RefLabel], style: GraphStyle, slot: UInt8) -> CGFloat {
        let painter = PillPainter(style: style, slot: slot)
        let pills = labels.reduce(CGFloat(0)) { $0 + painter.width($1) }
        return Space.s2 + pills + CGFloat(max(0, labels.count - 1)) * style.metrics.pillSpacing + Space.s3
    }

    /// Shows the labels of `row` starting at `cellFrame` (table coordinates), growing to the width they need
    /// (never past `maxWidth`).
    func show(
        row: Int, labels: [RefLabel], slot: UInt8, isSelected: Bool, style: GraphStyle, cellFrame: NSRect,
        maxWidth: CGFloat, in table: NSTableView
    ) {
        self.row = row
        self.labels = labels
        self.slot = slot
        self.style = style
        self.table = table
        isSelectedRow = isSelected
        let width = min(max(cellFrame.width, Self.naturalWidth(labels, style: style, slot: slot)), maxWidth)
        layoutPills(width: width, height: cellFrame.height)
        // NSTableView owns the stacking of its row views and may put recycled/layer-backed cells above
        // arbitrary children. Keep the opaque strip outside the table, above its entire document view.
        let host = table.enclosingScrollView?.contentView ?? table.superview ?? table
        host.addSubview(self, positioned: .above, relativeTo: nil)
        // Nothing may show through: no fade is ever left running, and the layer has the canvas behind it.
        layer?.removeAllAnimations()
        layer?.backgroundColor = style.colors.canvas
        layer?.opacity = 1
        alphaValue = 1
        isHidden = false
        let target = NSRect(x: cellFrame.minX, y: cellFrame.minY, width: width, height: cellFrame.height)
        // Apply geometry and content together. Resizing the cached layer stretched old glyphs over new ones.
        frame = host.pixelAligned(table.convert(target, to: host))
        needsDisplay = true
        displayIfNeeded()
    }

    /// Hides at once. (It used to fade out; a fade interrupted by the next hover could leave the strip
    /// half transparent over the cell's own pills.)
    func hide(animated: Bool = true) {
        guard !isHidden else { return }
        row = -1
        removeAllToolTips()
        layer?.removeAllAnimations()
        isHidden = true
    }

    private func layoutPills(width: CGFloat, height: CGFloat) {
        pillFrames.removeAll(keepingCapacity: true)
        regions.removeAll(keepingCapacity: true)
        removeAllToolTips()
        guard let style else { return }
        let metrics = style.metrics
        let painter = PillPainter(style: style, slot: slot)
        let pixels = GraphPixels(metrics, height: height, scale: table?.devicePixelsPerPoint ?? 2)
        var x = Space.s2
        for (index, label) in labels.enumerated() {
            // Labels that still do not fit (very long names in a narrow window) truncate, the last one first.
            let remaining = width - x - Space.s3
            let later = labels[(index + 1)...].reduce(CGFloat(0)) {
                $0 + min(painter.width($1), 60) + metrics.pillSpacing
            }
            guard remaining > 0 else { break }
            let pillWidth = min(remaining, max(metrics.pillHeight, min(painter.width(label), remaining - later)))
            let frame = NSRect(
                x: x, y: pixels.mid - pixels.pillHeight / 2, width: pillWidth, height: pixels.pillHeight)
            pillFrames.append((label, frame))
            regions += painter.regions(label, at: x, pixels: pixels, width: pillWidth)
            x += pillWidth + metrics.pillSpacing
        }
        for region in regions { addToolTip(region.rect, owner: self, userData: nil) }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let style, let context = NSGraphicsContext.current?.cgContext else { return }
        let colors = style.colors
        // The row's own look (canvas + hover or selection), opaque.
        context.setFillColor(colors.canvas)
        context.fill(bounds)
        if isSelectedRow {
            NSColor.controlAccentColor.withAlphaComponent(colors.variant.isDark ? 0.24 : 0.16).setFill()
        } else {
            ColorToken.stateHover.nsColor.setFill()
        }
        bounds.fill(using: .sourceOver)
        let painter = PillPainter(style: style, slot: slot)
        let pixels = GraphPixels(
            style.metrics, height: bounds.height, scale: window == nil ? 2 : devicePixelsPerPoint)
        for (label, frame) in pillFrames {
            _ = painter.draw(label, at: frame.minX, pixels: pixels, maxWidth: frame.width, context: context)
        }
    }

    func label(at point: NSPoint) -> RefLabel? {
        pillFrames.first { $0.1.contains(point) }?.0
    }

    // MARK: Events go to the table (selection, context menus, double-click)

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseMoved(with event: NSEvent) { table?.mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { table?.mouseMoved(with: event) }
    override func mouseDown(with event: NSEvent) { table?.mouseDown(with: event) }
    override func rightMouseDown(with event: NSEvent) { table?.rightMouseDown(with: event) }
    override func menu(for event: NSEvent) -> NSMenu? { table?.menu(for: event) }
}

extension RefsHoverView: @MainActor NSViewToolTipOwner {
    func view(
        _ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?
    )
        -> String
    {
        regions.first { $0.rect.contains(point) }?.toolTip ?? ""
    }
}

extension NSImage {
    /// A template image filled with `color` (for drawing symbols inside custom `draw(_:)`).
    func tinted(_ color: NSColor) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            self.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        return image
    }
}

/// Author name (the avatar is on the graph node, P2.13).
final class AuthorCellView: GraphDrawingCellView {
    var style: GraphStyle?
    var name = "" {
        didSet { needsDisplay = true }
    }
    var dimmed = false

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)
        layerContentsRedrawPolicy = .duringViewResize
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        guard let style, !name.isEmpty else { return }
        if dimmed { NSGraphicsContext.current?.cgContext.setAlpha(0.45) }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: style.secondaryFont, .foregroundColor: style.colors.textSecondary, .paragraphStyle: paragraph,
        ]
        let lineHeight = ceil(style.secondaryFont.ascender - style.secondaryFont.descender)
        (name as NSString).draw(
            with: NSRect(
                x: Space.s2, y: (bounds.height - lineHeight) / 2, width: max(0, bounds.width - Space.s4),
                height: lineHeight),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }
}

/// A single line of secondary text (date, short SHA).
final class TextCellView: GraphDrawingCellView {
    var style: GraphStyle?
    var text = "" {
        didSet { needsDisplay = true }
    }
    var monospaced = false
    var dimmed = false

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)
        layerContentsRedrawPolicy = .duringViewResize
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        guard let style, !text.isEmpty else { return }
        if dimmed { NSGraphicsContext.current?.cgContext.setAlpha(0.45) }
        let font = monospaced ? style.monoFont : style.secondaryFont
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: monospaced ? style.colors.textTertiary : style.colors.textSecondary,
            .paragraphStyle: paragraph,
        ]
        let lineHeight = ceil(font.ascender - font.descender)
        (text as NSString).draw(
            with: NSRect(
                x: Space.s2, y: (bounds.height - lineHeight) / 2, width: max(0, bounds.width - Space.s4),
                height: lineHeight),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }
}

/// Row background: hover and selection (system accent at 16 %/24 % + 2 pt leading accent bar).
final class GraphRowView: PixelAlignedTableRowView {
    var isHovered = false {
        didSet {
            guard oldValue != isHovered else { return }
            updateHover(animated: true)
        }
    }
    var isSearchMatch = false {
        didSet { if oldValue != isSearchMatch { needsDisplay = true } }
    }
    /// A hairline across the row's top edge, where the age of the commits changes (`SubjectCellView` shows the age).
    var startsAgeGroup = false {
        didSet { if oldValue != startsAgeGroup { ageLine.isHidden = !startsAgeGroup } }
    }
    private let hoverLayer = CALayer()
    private let ageLine = TopHairlineView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(hoverLayer)
        hoverLayer.opacity = 0
        // Its own layer, above the cells (which draw into the row's layer).
        ageLine.isHidden = true
        ageLine.wantsLayer = true
        ageLine.layer?.zPosition = 1
        addSubview(ageLine)
        canDrawSubviewsIntoLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hoverLayer.frame = bounds
        CATransaction.commit()
        ageLine.frame = bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            hoverLayer.backgroundColor = ColorToken.stateHover.nsColor.cgColor
        }
    }

    private func updateHover(animated: Bool) {
        if hoverLayer.backgroundColor == nil {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                hoverLayer.backgroundColor = ColorToken.stateHover.nsColor.cgColor
            }
        }
        CATransaction.begin()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !animated || reduceMotion {
            CATransaction.setDisableActions(true)
        } else {
            CATransaction.setAnimationDuration(isHovered ? MotionToken.hover.duration : 0.14)
        }
        hoverLayer.opacity = isHovered ? 1 : 0
        CATransaction.commit()
    }

    func resetHover() {
        isHovered = false
        updateHover(animated: false)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        if isSearchMatch && !isSelected {
            let isDark = Variant.resolve(effectiveAppearance).isDark
            NSColor.findHighlightColor.withAlphaComponent(isDark ? 0.18 : 0.22).setFill()
            bounds.fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        let isDark = Variant.resolve(effectiveAppearance).isDark
        NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.24 : 0.16).setFill()
        bounds.fill()
        NSColor.controlAccentColor.setFill()
        NSRect(x: 0, y: 0, width: pixelAligned(2), height: bounds.height).fill()
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

/// A hairline along the top edge. Decorative; lets every click through to the row.
private final class TopHairlineView: NSView {
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)
        layerContentsRedrawPolicy = .duringViewResize
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        ColorToken.borderSubtle.nsColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: pixelAligned(Border.hairline)).fill()
    }
}
