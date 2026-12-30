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
    @Environment(\.workspaceZoomFactor) private var zoom
    @Environment(\.isInsideZoomFontLayout) private var nested
    @Environment(\.isInZoomedListRow) private var inListRow
    @Environment(\.displayScale) private var displayScale
    /// From where the layout puts this view to the nearest device pixel.
    ///
    /// SwiftUI rounds the leading edge of a text to a device pixel when it draws, but not the trailing one. In a
    /// zoomed layout most positions fall between pixels, so the text lost up to half a pixel of the width it
    /// had asked for, and one label in seven was truncated with room to spare ("main" became "…").
    @State private var pixelOffset = CGSize.zero

    func body(content: Content) -> some View {
        let scale = nested ? 1 : zoom
        // Device pixels per point of the hosting view, whose coordinates are the global ones.
        let pixels = displayScale / scale
        ZoomFontLayout(scale: scale, wholePointWidth: isControlLabel, offset: scale == 1 ? .zero : pixelOffset) {
            content
                .font(font.scaled(by: zoom))
                .environment(\.isInsideZoomFontLayout, true)
                // The workspace rounds layout to zoomed pixels (`displayScale` × zoom). Inside the inverse
                // transform one point is one display point again, so text measures against real pixels.
                .environment(\.displayScale, pixels)
                .scaleEffect(1 / scale, anchor: .topLeading)
        }
        .onGeometryChange(for: CGSize.self) { proxy in
            guard inListRow else {
                return Self.offsetToPixel(
                    proxy.frame(in: .global).origin, scale: scale, pixels: pixels, isControl: isControl)
            }
            // The list zooms its rows from outside, so the row's own points are not zoomed yet.
            let origin = proxy.frame(in: .named(ZoomedListRowKey.spaceName)).origin
            return Self.offsetToPixel(
                CGPoint(x: origin.x * scale, y: origin.y * scale), scale: scale, pixels: pixels, isControl: isControl)
        } action: {
            pixelOffset = $0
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
            ZoomFontModifier(font: font ?? .system(size: Self.pointSize(controlSize)), isControlLabel: true))
    }

    static func pointSize(_ size: ControlSize) -> CGFloat {
        switch size {
        case .mini: NSFont.systemFontSize(for: .mini)
        case .small: NSFont.systemFontSize(for: .small)
        default: NSFont.systemFontSize
        }
    }
}

/// A system control drawn by the system at its real size, not magnified.
///
/// Controls such as a segmented picker place their labels on whole points of their own. The workspace zoom turns
/// those into fractions of a device pixel, and nothing outside the control can move them back. So the control is
/// taken out of the zoom, and follows it with the system's own means: the nearest control size, and a zoomed font.
private struct ZoomControl: ViewModifier {
    @Environment(\.workspaceZoomFactor) private var zoom
    @Environment(\.font) private var font
    @Environment(\.controlSize) private var controlSize

    func body(content: Content) -> some View {
        content
            .controlSize(ZoomedControlSize.nearest(controlSize, zoom: zoom))
            .modifier(
                ZoomFontModifier(
                    font: font ?? .system(size: ZoomControlLabel.pointSize(controlSize)), isControl: true))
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

    /// For a system control in the workspace that draws its own content: a segmented picker, a menu, a text field.
    /// Apply it last, outside the control's own modifiers.
    public func zoomedControl() -> some View { modifier(ZoomControl()) }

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
