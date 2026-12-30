import AppKit

/// Graph geometry per density (design §3.2). All values in points.
public struct GraphMetrics: Sendable, Equatable {
    public let rowHeight: CGFloat
    public let laneSpacing: CGFloat
    /// Lanes past `maxVisibleLanes` are squeezed to this spacing (and drawn at reduced opacity).
    public let compressedLaneSpacing: CGFloat
    public let leadingInset: CGFloat
    /// Regular commits: an initials avatar inside a lane-coloured ring (P2.13).
    public let nodeDiameter: CGFloat
    public let nodeRing: CGFloat
    /// Merge commits: a small solid disc in the lane colour.
    public let mergeDotDiameter: CGFloat
    public let edgeWidth: CGFloat
    public let maxVisibleLanes: Int
    public let pillHeight: CGFloat
    public let pillPadding: CGFloat
    public let pillSpacing: CGFloat
    /// Graph column never takes more than this share of the table width.
    public let maxGraphShare: CGFloat

    public static let compact = GraphMetrics(
        rowHeight: 26, laneSpacing: 20, compressedLaneSpacing: 6, leadingInset: 8, nodeDiameter: 18,
        nodeRing: 1.75, mergeDotDiameter: 8, edgeWidth: 1.75, maxVisibleLanes: 12, pillHeight: 18, pillPadding: 6,
        pillSpacing: 4, maxGraphShare: 0.4)

    public static let comfortable = GraphMetrics(
        rowHeight: 32, laneSpacing: 24, compressedLaneSpacing: 6, leadingInset: 10, nodeDiameter: 22,
        nodeRing: 2, mergeDotDiameter: 10, edgeWidth: 2, maxVisibleLanes: 12, pillHeight: 20, pillPadding: 7,
        pillSpacing: 4, maxGraphShare: 0.4)

    /// The lane-coloured bar at the graph column's trailing edge of each commit row.
    public static let recoveryDash: [CGFloat] = [3, 3]

    public static let laneBarWidth: CGFloat = 2

    public static func forDensity(_ density: Density) -> GraphMetrics {
        density == .compact ? .compact : .comfortable
    }

    /// x of a lane centre inside the graph column.
    public func laneX(_ lane: Int) -> CGFloat {
        if lane < maxVisibleLanes { return leadingInset + (CGFloat(lane) + 0.5) * laneSpacing }
        return leadingInset + CGFloat(maxVisibleLanes) * laneSpacing
            + (CGFloat(lane - maxVisibleLanes) + 0.5) * compressedLaneSpacing
    }

    /// Column width needed for `lanes` lanes.
    public func columnWidth(lanes: Int) -> CGFloat {
        let visible = min(lanes, maxVisibleLanes)
        let compressed = max(0, lanes - maxVisibleLanes)
        return leadingInset * 2 + CGFloat(visible) * laneSpacing + CGFloat(compressed) * compressedLaneSpacing
    }
}

/// The graph's geometry in whole device pixels, for one row at one zoom and display.
///
/// Discs, bars, lines and pills are points in `GraphMetrics`; under the workspace zoom most of them end between two
/// pixels (a 22 pt disc is 27.5 px at 125 %) and get soft edges. Here every length is a whole number of pixels, and
/// disc and line widths are both even or both odd, so one centre puts the edges of both on the grid.
public struct GraphPixels: Sendable, Equatable {
    /// Device pixels per point.
    public let scale: CGFloat
    public let edgeWidth: CGFloat
    public let nodeDiameter: CGFloat
    public let nodeRing: CGFloat
    public let mergeDotDiameter: CGFloat
    public let pillHeight: CGFloat
    public let hairline: CGFloat
    /// The vertical centre of the row's disc, pills and connector.
    public let mid: CGFloat
    private let isOdd: Bool

    public init(_ metrics: GraphMetrics, height: CGFloat, scale: CGFloat) {
        func pixels(_ points: CGFloat) -> CGFloat { max(1, (points * scale).rounded()) }
        let edge = pixels(metrics.edgeWidth)
        let isOdd = Int(edge) % 2 == 1
        /// The nearest whole number of pixels that is odd or even like the line.
        func matching(_ points: CGFloat) -> CGFloat {
            let nearest = pixels(points)
            guard (Int(nearest) % 2 == 1) != isOdd else { return nearest }
            return points * scale >= nearest || nearest == 1 ? nearest + 1 : nearest - 1
        }
        self.scale = scale
        self.isOdd = isOdd
        edgeWidth = edge / scale
        nodeDiameter = matching(metrics.nodeDiameter) / scale
        nodeRing = pixels(metrics.nodeRing) / scale
        mergeDotDiameter = matching(metrics.mergeDotDiameter) / scale
        pillHeight = matching(metrics.pillHeight) / scale
        hairline = pixels(1) / scale
        let half: CGFloat = isOdd ? 0.5 : 0
        mid = ((height / 2 * scale - half).rounded() + half) / scale
    }

    /// The centre nearest to `x` for a disc or a vertical line.
    public func center(_ x: CGFloat) -> CGFloat {
        let half: CGFloat = isOdd ? 0.5 : 0
        return ((x * scale - half).rounded() + half) / scale
    }

    /// `length` or position as a whole number of pixels.
    public func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }

    /// The horizontal connector between a row's labels and its disc.
    public func connector(from x0: CGFloat, to x1: CGFloat) -> CGRect {
        CGRect(x: x0, y: snap(mid), width: max(0, x1 - x0), height: hairline)
    }
}

/// Lane colours resolved once per appearance into `CGColor`s (no per-draw `NSColor` resolution).
@MainActor public final class GraphColorTable {
    public private(set) var lanes: [CGColor] = []
    public private(set) var laneFills: [CGColor] = []
    public private(set) var laneOutlines: [CGColor] = []
    public private(set) var canvas: CGColor = .clear
    public private(set) var neutralFill: CGColor = .clear
    public private(set) var textPrimary: NSColor = .labelColor
    public private(set) var textSecondary: NSColor = .secondaryLabelColor
    public private(set) var textTertiary: NSColor = .tertiaryLabelColor
    public private(set) var warning: CGColor = .clear
    public private(set) var variant: Variant = .light
    private var resolvedFor: NSAppearance.Name?
    private var resolvedIncreaseContrast = false

    public init() {}

    /// Re-resolves when the appearance (or Increase Contrast) changed. Returns true if it did.
    @discardableResult
    public func update(for appearance: NSAppearance) -> Bool {
        let name = appearance.name
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        guard name != resolvedFor || contrast != resolvedIncreaseContrast || lanes.isEmpty else { return false }
        resolvedFor = name
        resolvedIncreaseContrast = contrast
        let variant = Variant.resolve(appearance)
        self.variant = variant
        func cg(_ rgba: RGBA) -> CGColor {
            CGColor(srgbRed: rgba.red, green: rgba.green, blue: rgba.blue, alpha: rgba.alpha)
        }
        let slots = LaneColor.allCases.map { $0.spec.value(for: variant) }
        lanes = slots.map(cg)
        laneFills = slots.map { cg($0.opacity(variant.isDark ? 0.22 : 0.14)) }
        laneOutlines = slots.map { cg($0.opacity(0.6)) }
        canvas = cg(ColorToken.surfaceCanvas.spec.value(for: variant))
        neutralFill = cg(ColorToken.stateHover.spec.value(for: variant).opacity(variant.isDark ? 0.10 : 0.07))
        warning = cg(ColorToken.statusWarning.spec.value(for: variant))
        textPrimary = ColorToken.textPrimary.nsColor
        textSecondary = ColorToken.textSecondary.nsColor
        textTertiary = ColorToken.textTertiary.nsColor
        return true
    }

    public func lane(_ slot: UInt8) -> CGColor { lanes.isEmpty ? .black : lanes[Int(slot) % lanes.count] }
}

/// Deterministic initials-avatar colours (no network, design §2): a stable hash of the email picks one
/// of the lane hues (avatars are small marks next to text, so lane hues read as "a person", not a lane).
public enum AvatarStyle {
    public static func initials(for name: String) -> String {
        let words = name.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "-" || $0 == "_" })
        let letters = words.prefix(2).compactMap(\.first).map { String($0).uppercased() }
        return letters.isEmpty ? "?" : letters.joined()
    }

    public static func colorSlot(forHash hash: UInt64) -> Int { Int(hash % UInt64(LaneColor.allCases.count)) }
}

/// Fonts used by the graph's custom-drawn cells and the navigator (type scale variants of `TypeToken`).
public enum GraphTypography {
    public static var subject: NSFont { TypeToken.body.nsFont }
    public static var subjectEmphasized: NSFont { .systemFont(ofSize: TypeToken.body.size, weight: .semibold) }
    public static var pill: NSFont { .systemFont(ofSize: TypeToken.caption.size, weight: .medium) }
    public static var pillEmphasized: NSFont { .systemFont(ofSize: TypeToken.caption.size, weight: .semibold) }
    /// Initials inside an avatar node of `diameter` points.
    public static func nodeInitials(diameter: CGFloat) -> NSFont {
        .systemFont(ofSize: (diameter * 0.4).rounded(), weight: .semibold)
    }
    public static var secondary: NSFont { TypeToken.callout.nsFont }
    /// The time tag at the end of a row where the time changes.
    public static var timeTag: NSFont { .systemFont(ofSize: TypeToken.micro.size, weight: .medium) }
    public static var mono: NSFont { TypeToken.monoCaption.nsFont }
    /// Navigator rows are one point larger than the system text size; the current branch is semibold.
    public static var sidebar: NSFont { .systemFont(ofSize: NSFont.systemFontSize + 1) }
    public static var sidebarEmphasized: NSFont { .systemFont(ofSize: NSFont.systemFontSize + 1, weight: .semibold) }
    public static var sidebarSection: NSFont { .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold) }
}
