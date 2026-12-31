import SwiftUI

private struct WorkspaceZoomKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

private struct ZoomFontLayoutKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ZoomedListRowKey: EnvironmentKey {
    /// The coordinate space of the enclosing list row's content.
    static let spaceName = "ZoomedListRow"
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The workspace's visual scale. Fonts render at this point size rather than enlarging cached glyphs.
    public var workspaceZoomFactor: CGFloat {
        get { self[WorkspaceZoomKey.self] }
        set { self[WorkspaceZoomKey.self] = newValue }
    }

    fileprivate var isInsideZoomFontLayout: Bool {
        get { self[ZoomFontLayoutKey.self] }
        set { self[ZoomFontLayoutKey.self] = newValue }
    }

    fileprivate var isInZoomedListRow: Bool {
        get { self[ZoomedListRowKey.self] }
        set { self[ZoomedListRowKey.self] = newValue }
    }
}

/// A larger native font keeps the same logical layout space. The inverse transform cancels the
/// enclosing workspace transform, so the final glyph is drawn at its actual display size.
struct ZoomFontLayout: Layout {
    let scale: CGFloat
    /// Asks for a width of whole points. System controls round the width they give their label down to that,
    /// which truncates a zoomed label ("Amend last com…").
    var wholePointWidth = false
    /// Moves the content onto the device pixel grid (`ZoomFontModifier.pixelOffset`).
    var offset = CGSize.zero

    private func expanded(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: proposal.width.map { $0 * scale }, height: proposal.height.map { $0 * scale })
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let size = child.sizeThatFits(expanded(proposal))
        let width = size.width / scale
        return CGSize(
            width: wholePointWidth && scale != 1 ? (width - 0.001).rounded(.up) : width, height: size.height / scale)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: CGPoint(x: bounds.minX + offset.width, y: bounds.minY + offset.height), anchor: .topLeading,
            proposal: expanded(ProposedViewSize(bounds.size)))
    }

    func explicitAlignment(
        of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
        subviews: Subviews, cache: inout ()
    ) -> CGFloat? {
        guard guide == .firstTextBaseline || guide == .lastTextBaseline, let child = subviews.first else { return nil }
        return child.dimensions(in: expanded(ProposedViewSize(bounds.size)))[guide] / scale
    }
}

private struct ZoomFontModifier: ViewModifier {
    let font: Font
    var isControlLabel = false
    /// A whole system control, not a text: it starts exactly on a pixel.
    var isControl = false
    /// Only for a text field: its height is checked (`FieldRenewal`).
    var field: FieldRenewal.Field?
    @Environment(\.workspaceZoomFactor) private var zoom
    @Environment(\.fontResolutionContext) private var fonts
    @Environment(\.isInsideZoomFontLayout) private var nested
    @Environment(\.isInZoomedListRow) private var inListRow
    @Environment(\.displayScale) private var displayScale
    /// From where the layout puts this view to the nearest device pixel.
    ///
    /// SwiftUI rounds the leading edge of a text to a device pixel when it draws, but not the trailing one. In a
    /// zoomed layout most positions fall between pixels, so the text lost up to half a pixel of the width it
    /// had asked for, and one label in seven was truncated with room to spare ("main" became "…").
    @State private var pixelOffset = CGSize.zero
    /// Counts up to have the position reported again.
    @State private var checks = 0
    @State private var renewal = FieldRenewal()
    @State private var swing = PixelSwing()

    private struct Position: Equatable {
        let offset: CGSize
        /// Only of a field, in points of the screen.
        let fieldSize: CGSize?
        /// A wrong height is often the one of the last zoom: without this nothing would have changed.
        let scale: CGFloat
        let check: Int
    }

    func body(content: Content) -> some View {
        let scale = nested ? 1 : zoom
        // Device pixels per point of the hosting view, whose coordinates are the global ones.
        let pixels = displayScale / scale
        ZoomFontLayout(scale: scale, wholePointWidth: isControlLabel, offset: scale == 1 ? .zero : pixelOffset) {
            content
                .font(renewal.font(at: zoom, in: fonts).map { Font($0) } ?? font.scaled(by: zoom))
                .environment(\.isInsideZoomFontLayout, true)
                // The workspace rounds layout to zoomed pixels (`displayScale` × zoom). Inside the inverse
                // transform one point is one display point again, so text measures against real pixels.
                .environment(\.displayScale, pixels)
                .scaleEffect(1 / scale, anchor: .topLeading)
        }
        .onGeometryChange(for: Position.self) { [checks, isControl, isField = field != nil, inListRow] proxy in
            var origin = proxy.frame(in: inListRow ? .named(ZoomedListRowKey.spaceName) : .global).origin
            // The list zooms its rows from outside, so the row's own points are not zoomed yet.
            if inListRow { origin = CGPoint(x: origin.x * scale, y: origin.y * scale) }
            return Position(
                offset: Self.offsetToPixel(origin, scale: scale, pixels: pixels, isControl: isControl),
                fieldSize: isField ? CGSize(width: proxy.size.width * scale, height: proxy.size.height * scale) : nil,
                scale: scale, check: checks)
        } action: { position in
            let isRenewed =
                if let size = position.fieldSize, let field {
                    renewal.renew(size: size, field: field, font: zoomedFont, zoom: zoom, in: fonts)
                } else { false }
            guard isRenewed || position.offset != pixelOffset else { return }
            guard isRenewed || !swing.isEndless(from: pixelOffset, to: position.offset) else { return }
            pixelOffset = position.offset
            // A zoom change moves a view several times in one frame, and SwiftUI drops the third report: the label kept
            // the offset of a place it had already left. So it looks once more when the frame is done.
            Task { @MainActor in checks += 1 }
        }
        // A field may have the height of the last zoom, and the report of that may be the one SwiftUI drops.
        .onChange(of: zoom) {
            guard field != nil else { return }
            renewal.startOver()
            Task { @MainActor in checks += 1 }
        }
    }

    private var zoomedFont: NSFont { font.scaled(by: zoom).resolve(in: fonts).ctFont as NSFont }
}

/// Notices that a view is moved back and forth between the same two places.
///
/// A system control may have another size on the pixel grid than off it. Where the size decides the place, moving the
/// control onto the grid moves it off again, and the main thread would never be done. Half a pixel is not worth that.
struct PixelSwing {
    private static let limit = 6
    /// Moves further apart have a reason of their own: someone opens and closes a panel.
    private static let pause: TimeInterval = 0.1

    private var previous: CGSize?
    private var time: TimeInterval = 0
    private var count = 0

    mutating func isEndless(
        from offset: CGSize, to next: CGSize, at now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        count = next == previous && now - time < Self.pause ? count + 1 : 0
        previous = offset
        time = now
        return count > Self.limit
    }
}

/// Has a text field measured again when SwiftUI gave it the height of another font.
///
/// SwiftUI remembers the line height of a font under the address of a temporary font object. When the next font lands
/// at the same address, the field gets the old height without being measured: one zoom step in about seventy
/// left a filter field at 17 points instead of 23, with its text cut off. The right height is known, and the field gets
/// a font of ours. Ours are kept, so each has an address of its own.
struct FieldRenewal {
    /// In practice the first one is right. The limit is for a field that is higher for a reason of its own.
    private static let limit = 8
    /// What the fonts were made for.
    private struct Purpose: Equatable {
        let zoom: CGFloat
        let context: Font.Context?
    }
    private var purpose: Purpose?
    private var fonts: [NSFont] = []
    /// Since the height was right, or the zoom changed.
    private var tries = 0

    /// The font to use instead of SwiftUI's.
    func font(at zoom: CGFloat, in context: Font.Context?) -> NSFont? {
        purpose == Purpose(zoom: zoom, context: context) ? fonts.last : nil
    }

    /// - Returns: Whether the field gets a new font, and its height has to be looked at again.
    @MainActor mutating func renew(
        size: CGSize, field: Field, font: NSFont, zoom: CGFloat, in context: Font.Context?
    ) -> Bool {
        if field.fits(size, font: font) {
            startOver()
            return false
        }
        let purpose = Purpose(zoom: zoom, context: context)
        if purpose != self.purpose { self = FieldRenewal(purpose: purpose) }
        guard tries < Self.limit else { return false }
        tries += 1
        // For the same size the system could hand out the same font again. No one can see the difference.
        fonts.append(font.withSize(font.pointSize * (1 + CGFloat(tries) / 4_194_304)))
        return true
    }

    /// The zoom changed: a level that was given up gets another chance.
    mutating func startOver() {
        guard tries > 0 else { return }
        tries = 0
        // The last one is in use.
        fonts.removeFirst(fonts.count - 1)
    }

    /// What decides how high a text field is.
    struct Field: Equatable {
        var text = ""
        /// How many lines it may show.
        var lines = 1...1

        /// The height of the last font can be the right one for another number of lines, so the lines are counted.
        @MainActor func fits(_ size: CGSize, font: NSFont) -> Bool {
            let emptyLine = NSLayoutManager().defaultLineHeight(for: font)
            func isHigh(_ count: Int, _ line: CGFloat) -> Bool { abs(size.height - CGFloat(count) * line) <= 0.5 }
            guard lines.count > 1, !text.isEmpty else { return isHigh(lines.lowerBound, emptyLine) }
            func height(_ text: String, width: CGFloat) -> CGFloat {
                NSAttributedString(string: text, attributes: [.font: font])
                    .boundingRect(with: CGSize(width: width, height: 0), options: .usesLineFragmentOrigin).height
            }
            // Lines of text can be a point higher than those of an empty field.
            let line = height("x", width: 0)
            // More than any field shows. The last line counts even when nothing is on it yet.
            let shown = String(text.prefix(4000)) + "x"
            // The field keeps a small margin at its sides, which may just decide where a line wraps.
            return [0, 4].contains { margin in
                let count = Int((height(shown, width: size.width - margin) / line).rounded())
                let visible = min(max(count, lines.lowerBound), lines.upperBound)
                return isHigh(visible, line) || isHigh(visible, emptyLine)
            }
        }
    }
}

extension ZoomFontModifier {
    /// In the points of the zoomed layout. Coarse steps keep floating-point noise from laying the view out again.
    nonisolated fileprivate static func offsetToPixel(
        _ origin: CGPoint, scale: CGFloat, pixels: CGFloat, isControl: Bool
    ) -> CGSize {
        guard scale != 1, pixels > 0 else { return .zero }
        func offset(_ value: CGFloat, inset: CGFloat) -> CGFloat {
            let position = (value * pixels * 256).rounded() / 256
            return (position.rounded() + inset - position) / pixels / scale
        }
        // Drawing starts at the pixel this rounds to and ends where the frame ends, so what the frame lies
        // inside the pixel is width gained. Less than half a pixel, or it would round to the next one.
        return CGSize(
            width: offset(origin.x, inset: isControl ? 0 : 0.4375),
            height: offset(origin.y, inset: isControl ? 0 : 1 / 32))
    }
}

struct ZoomTypeStyle: ViewModifier {
    let token: TypeToken
    @Environment(\.workspaceZoomFactor) private var zoom

    func body(content: Content) -> some View {
        content
            .lineSpacing(max(0, token.lineHeight - token.naturalLineHeight) * zoom)
            .tracking(token.tracking * zoom)
            .textCase(token.isUppercase ? .uppercase : nil)
            .scaledFont(token.font)
    }
}

/// `scaledFont` with the font the label already has: the inherited one, or the system's for its control size.
private struct ZoomControlLabel: ViewModifier {
    @Environment(\.font) private var font
    @Environment(\.controlSize) private var controlSize

    func body(content: Content) -> some View {
        content.modifier(
            ZoomFontModifier(
                font: font ?? .system(size: ZoomedControlSize.pointSize(controlSize)), isControlLabel: true))
    }
}

/// A system control drawn by the system at its real size, not magnified.
///
/// Controls such as a segmented picker place their labels on whole points of their own. The workspace zoom turns
/// those into fractions of a device pixel, and nothing outside the control can move them back. So the control is
/// taken out of the zoom, and follows it with the system's own means: the nearest control size, and a zoomed font.
private struct ZoomControl: ViewModifier {
    var field: FieldRenewal.Field?
    @Environment(\.workspaceZoomFactor) private var zoom
    @Environment(\.font) private var font
    @Environment(\.controlSize) private var controlSize

    func body(content: Content) -> some View {
        let size = ZoomedControlSize.nearest(controlSize, zoom: zoom)
        content
            .controlSize(size)
            // The system rounds its small sizes slightly and its large ones fully. The shape stays the one the
            // control has at 100 %, whatever size the zoom picks.
            .buttonBorderShape(ZoomedControlSize.shape(controlSize))
            .modifier(
                ZoomFontModifier(
                    font: font ?? .system(size: ZoomedControlSize.pointSize(controlSize)), isControl: true,
                    field: field))
    }
}

/// The system control size that comes nearest to a zoomed one.
public enum ZoomedControlSize {
    /// Heights of the system's push buttons and segmented controls (macOS 26).
    private static let heights: [(size: ControlSize, height: CGFloat)] = [
        (.mini, 16), (.small, 20), (.regular, 24), (.large, 28), (.extraLarge, 36),
    ]

    public static func nearest(_ size: ControlSize, zoom: CGFloat) -> ControlSize {
        guard zoom != 1, let base = heights.first(where: { $0.size == size })?.height else { return size }
        let wanted = base * zoom
        return heights.min { abs($0.height - wanted) < abs($1.height - wanted) }?.size ?? size
    }

    /// The size of the system's own labels in a control of this size.
    static func pointSize(_ size: ControlSize) -> CGFloat {
        switch size {
        case .mini: NSFont.systemFontSize(for: .mini)
        case .small: NSFont.systemFontSize(for: .small)
        default: NSFont.systemFontSize
        }
    }

    /// The outline the system gives a control of this size.
    static func shape(_ size: ControlSize) -> ButtonBorderShape {
        switch size {
        case .large, .extraLarge: .capsule
        default: .roundedRectangle
        }
    }
}

/// A system button style whose label is drawn at the workspace's zoomed size.
///
/// System styles draw their label at 100 % and let the zoom stretch it. The button itself stays the system's.
public struct ZoomButtonStyle<Base: PrimitiveButtonStyle>: PrimitiveButtonStyle {
    let base: Base

    public func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role) {
            configuration.trigger()
        } label: {
            configuration.label.zoomedLabel()
        }
        .buttonStyle(base)
    }
}

private struct ZoomCheckboxStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(isOn: configuration.$isOn) { configuration.label.zoomedLabel() }.toggleStyle(.checkbox)
    }
}

private struct OutsideWorkspaceZoom: ViewModifier {
    func body(content: Content) -> some View {
        content.environment(\.workspaceZoomFactor, 1).environment(\.isInsideZoomFontLayout, false)
            .environment(\.isInZoomedListRow, false)
    }
}

extension View {
    /// For the label of a system control (button, menu, toggle) or a symbol without its own size: keeps the
    /// font it would have had, drawn at the workspace's zoomed size.
    public func zoomedLabel() -> some View { modifier(ZoomControlLabel()) }

    /// A system button style for workspace content. Use it instead of `buttonStyle` with a system style.
    public func zoomedButton<Base: PrimitiveButtonStyle>(_ base: Base) -> some View {
        buttonStyle(ZoomButtonStyle(base: base))
    }

    /// For a system control in the workspace that draws its own content: a pop-up button, a menu. For a segmented
    /// picker there is `SegmentSwitch`.
    /// Apply it last, outside the control's own modifiers.
    public func zoomedControl() -> some View { modifier(ZoomControl()) }

    /// The same for a text field of one line.
    public func zoomedField() -> some View { modifier(ZoomControl(field: .init())) }

    /// A checkbox for workspace content.
    public func zoomedCheckbox() -> some View { toggleStyle(ZoomCheckboxStyle()) }

    /// For the content of a `List` row in the workspace. A list draws each row in a host of its own, which it puts
    /// on a whole pixel; the global position it reports there mixes zoomed and unzoomed points.
    public func zoomedListRow() -> some View {
        coordinateSpace(.named(ZoomedListRowKey.spaceName)).environment(\.isInZoomedListRow, true)
    }

    /// For a sheet or popover presented from workspace content: its window is not zoomed, but it inherits the
    /// environment of the view that presents it.
    public func outsideWorkspaceZoom() -> some View { modifier(OutsideWorkspaceZoom()) }

    /// Render text and font-based symbols at the workspace's destination size without resizing their layout.
    public func scaledFont(_ font: Font) -> some View { modifier(ZoomFontModifier(font: font)) }

    /// The same for a text field without a frame of its own.
    /// - Parameters:
    ///   - text: What the field shows. Only needed for more than one line.
    ///   - lines: How many lines it may show.
    public func scaledField(_ font: Font, text: String = "", lines: ClosedRange<Int> = 1...1) -> some View {
        modifier(ZoomFontModifier(font: font, field: .init(text: text, lines: lines)))
    }
}

/// The small system spinner for workspace content. The system draws it at 2 pixels per point and no more, so
/// above 100 % it keeps its size instead of being enlarged.
public struct ZoomedSpinner: View {
    @Environment(\.workspaceZoomFactor) private var zoom

    public init() {}

    public var body: some View {
        ProgressView().controlSize(.small).scaleEffect(1 / max(1, zoom))
    }
}
