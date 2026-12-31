import SwiftUI

/// The tab strip's sizes (design §3.1). Tabs take the toolbar's whole height and touch each other.
public enum TabMetrics {
    public static let minWidth: CGFloat = 132
    public static let maxWidth: CGFloat = 232
    /// The unified toolbar's height; the strip follows the real one where it differs.
    public static let height: CGFloat = 52
    public static let spacing: CGFloat = 0
    public static let statusDot: CGFloat = 6
    public static let newTabButton: CGFloat = 40
    public static let horizontalPadding: CGFloat = Space.s5
    /// The accent line along the selected tab's bottom edge.
    public static let selectionLine: CGFloat = 2
}

/// Profile capsule metrics (design §3.1).
public enum ProfileMetrics {
    public static let avatar: CGFloat = 18
    /// Below this window width the capsule shows only the avatar.
    public static let nameHiddenBelowWindowWidth: CGFloat = 1100
    public static let largeAvatar: CGFloat = 28
}

/// Content-overlay values.
public enum OverlayMetrics {
    /// Opacity of `surface.canvas` under the folder drop overlay (opaque content, not glass).
    public static let dropCanvasOpacity: Double = 0.92
    public static let dropDash: [CGFloat] = [8, 5]
    public static let dropLineWidth: CGFloat = 2
    /// Loading placeholders appear only after this delay, so fast loads never flash.
    public static let loadingPlaceholderDelay: Duration = .milliseconds(150)
}

/// Profile identity colors: neighbors of the lane palette (never lane-identical, so a profile is never
/// mistaken for a graph lane).
public enum ProfileColor: Int, CaseIterable, Sendable {
    case indigo, lagoon, fern, amber, coral, violet, orchid, graphite

    public var name: String {
        switch self {
        case .indigo: "Indigo"
        case .lagoon: "Lagoon"
        case .fern: "Fern"
        case .amber: "Amber"
        case .coral: "Coral"
        case .violet: "Violet"
        case .orchid: "Orchid"
        case .graphite: "Graphite"
        }
    }

    public var spec: ColorSpec {
        switch self {
        case .indigo: ColorSpec(light: RGBA(0x5157B8), dark: RGBA(0x9DA1EE))
        case .lagoon: ColorSpec(light: RGBA(0x1C7C8F), dark: RGBA(0x6CC6D6))
        case .fern: ColorSpec(light: RGBA(0x467E3A), dark: RGBA(0x93C985))
        case .amber: ColorSpec(light: RGBA(0xA35C1E), dark: RGBA(0xEEA56B))
        case .coral: ColorSpec(light: RGBA(0xB23F45), dark: RGBA(0xEE8C8F))
        case .violet: ColorSpec(light: RGBA(0x7F48A8), dark: RGBA(0xC59BE3))
        case .orchid: ColorSpec(light: RGBA(0xB0467F), dark: RGBA(0xEE97C4))
        case .graphite: ColorSpec(light: RGBA(0x59616B), dark: RGBA(0xA7AEB8))
        }
    }

    /// Initials drawn on the swatch.
    public static let initials = ColorSpec(light: RGBA(0xFFFFFF), dark: RGBA(0x121316))

    public static func at(_ index: Int) -> ProfileColor {
        ProfileColor(rawValue: ((index % allCases.count) + allCases.count) % allCases.count) ?? .indigo
    }
}

extension ProfileColor {
    @MainActor public var color: Color { Color(nsColor: spec.dynamicColor(named: "jit.profile.\(rawValue)")) }
    @MainActor public static var initialsColor: Color {
        Color(nsColor: initials.dynamicColor(named: "jit.profile.initials"))
    }
}

// MARK: - Tabs

/// A tab's surface: flat and as high as the toolbar, divided from the next tab by a hairline. The selected tab
/// has an accent wash and an accent line at its bottom edge. The toolbar below is the only glass.
public struct TabSurface: ViewModifier {
    let isSelected: Bool
    let isHovered: Bool
    let isLifted: Bool

    public func body(content: Content) -> some View {
        content
            .background {
                // A tab that is being dragged covers the ones it passes.
                if isLifted { ColorToken.surfaceChromeOpaque.color }
                if isSelected { ColorToken.accentMuted.color } else if isHovered { ColorToken.stateHover.color }
            }
            .overlay(alignment: .trailing) { divider }
            .overlay(alignment: .leading) { if isLifted { divider } }
            .overlay(alignment: .bottom) {
                if isSelected { ColorToken.accentBase.color.frame(height: TabMetrics.selectionLine) }
            }
    }

    private var divider: some View { Hairline(.vertical, color: ColorToken.borderStrong.color) }
}

extension View {
    public func tabSurface(isSelected: Bool, isHovered: Bool, isLifted: Bool = false) -> some View {
        modifier(TabSurface(isSelected: isSelected, isHovered: isHovered, isLifted: isLifted))
    }
}

// MARK: - Close button

/// The ✕ that closes a tab, a panel, a chip or a message. Under the pointer it gets a wash and a stronger
/// glyph, so it is clear what a click hits. The whole box takes clicks.
public struct CloseButton: View {
    public enum Size {
        /// Inside a tab or a chip.
        case small
        /// In the corner of a panel or a message.
        case regular

        var box: CGFloat { self == .small ? 20 : 24 }
        var glyph: CGFloat { self == .small ? 9 : 12 }
    }

    let label: String
    let help: String?
    let size: Size
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// - Parameters:
    ///   - label: what VoiceOver reads, such as "Close diff".
    ///   - help: the tooltip; the label when there is none.
    public init(_ label: String, help: String? = nil, size: Size = .regular, action: @escaping () -> Void) {
        self.label = label
        self.help = help
        self.size = size
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .symbolSize(size.glyph, weight: .semibold)
                .foregroundStyle(.token(isHovered ? .textPrimary : .textSecondary))
                .frame(width: size.box, height: size.box)
                .background(
                    isHovered ? ColorToken.statePressed.color : .clear,
                    in: RoundedRectangle(cornerRadius: Radius.sm, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : MotionToken.hover.animation, value: isHovered)
        .help(help ?? label)
        .accessibilityLabel(label)
    }
}
