import SwiftUI

// Liquid Glass usage rules (ADR-0006, docs/design-system.md):
// - Glass only on chrome: toolbar items, sidebar, floating controls, popovers, sheets.
// - System components first (toolbars, NavigationSplitView sidebars, `.glass`/`.glassProminent`
//   button styles render glass and handle Reduce Transparency themselves).
// - Custom glass goes through `jitGlass(in:)` only — the one place in the codebase that calls
//   `glassEffect`. Neighbouring glass shares one `GlassEffectContainer` (`GlassControlGroup`).
// - Untinted by default; `accent.tint` only on the single primary action of a surface.
// - Never on rows, cells, cards or anything inside scrolling content. Never animated while idle.

/// Glass-cost A/B switch (P6.2, design §4.1): `-JitOpaqueChrome YES` replaces Jit's own glass (tab strip,
/// capsules, floating bars) with the Reduce Transparency opaque surfaces, so Instruments can attribute GPU
/// cost to glass. Inert unless the argument is passed; system chrome (toolbar, sidebar, popovers) stays system.
public enum GlassPolicy {
    public static let opaqueChrome: Bool = UserDefaults.standard.bool(forKey: "JitOpaqueChrome")
}

private struct OpaqueChromeKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Renders Jit's glass as the opaque Reduce Transparency surface (snapshot tests force this; the system
    /// setting itself is read-only).
    public var jitOpaqueChrome: Bool {
        get { self[OpaqueChromeKey.self] }
        set { self[OpaqueChromeKey.self] = newValue }
    }
}

/// The outline of Jit's own glass controls (bars, fields, chips): a rounded rectangle, not a capsule (0.0.3).
public enum ChromeShape {
    public static var control: RoundedRectangle { RoundedRectangle(cornerRadius: Radius.md, style: .continuous) }
}

/// Applies Liquid Glass to a custom chrome control, or an opaque chrome surface when Reduce
/// Transparency is on.
public struct GlassSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    let interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.jitOpaqueChrome) private var forcedOpaque

    public func body(content: Content) -> some View {
        if reduceTransparency || GlassPolicy.opaqueChrome || forcedOpaque {
            content
                .background(ColorToken.surfaceChromeOpaque.color, in: shape)
                .hairlineBorder(ColorToken.borderStrong.color, in: shape)
        } else {
            content.glassEffect(.regular.interactive(interactive), in: shape)
        }
    }
}

extension View {
    /// Custom glass for a chrome control. Prefer system components; see the rules above.
    public func jitGlass<S: InsettableShape>(in shape: S, interactive: Bool = true) -> some View {
        modifier(GlassSurface(shape: shape, interactive: interactive))
    }

    /// The single primary action of a surface: system prominent glass button tinted with `accent.tint`.
    /// (Opaque bordered-prominent under `-JitOpaqueChrome` / `jitOpaqueChrome`.)
    public func primaryGlassButton() -> some View {
        modifier(GlassButtonStyle(role: .primary))
    }

    /// Untinted system prominent glass (Design System gallery comparison only).
    public func untintedProminentGlassButton() -> some View {
        modifier(GlassButtonStyle(role: .untintedProminent))
    }

    /// A secondary chrome action: untinted system glass button. (Bordered when opaque.)
    public func secondaryGlassButton() -> some View {
        modifier(GlassButtonStyle(role: .secondary))
    }

    /// A toggle that looks like `secondaryGlassButton` and stays pressed while it is on. Its label needs
    /// `zoomedLabel()`: a custom button style (which would add it) does not know whether the toggle is on.
    public func secondaryGlassToggle() -> some View { modifier(GlassToggleStyle()) }
}

private struct GlassToggleStyle: ViewModifier {
    @Environment(\.jitOpaqueChrome) private var forcedOpaque

    @ViewBuilder func body(content: Content) -> some View {
        if GlassPolicy.opaqueChrome || forcedOpaque {
            content.toggleStyle(.button).buttonStyle(.bordered)
        } else {
            content.toggleStyle(.button).buttonStyle(.glass)
        }
    }
}

/// System glass button styles, or their opaque bordered counterparts for the glass-cost A/B and snapshots.
/// (System glass buttons follow Reduce Transparency by themselves.) The label is drawn at the workspace zoom.
struct GlassButtonStyle: ViewModifier {
    enum Role { case primary, untintedProminent, secondary }
    let role: Role
    @Environment(\.jitOpaqueChrome) private var forcedOpaque

    func body(content: Content) -> some View {
        let opaque = GlassPolicy.opaqueChrome || forcedOpaque
        switch (role, opaque) {
        case (.primary, false): content.zoomedButton(.glassProminent).tint(ColorToken.accentTint.color)
        case (.primary, true): content.zoomedButton(.borderedProminent).tint(ColorToken.accentTint.color)
        case (.untintedProminent, false): content.zoomedButton(.glassProminent)
        case (.untintedProminent, true): content.zoomedButton(.borderedProminent)
        case (.secondary, false): content.zoomedButton(.glass)
        case (.secondary, true): content.zoomedButton(.bordered)
        }
    }
}

/// A symbol that is the whole label of a glass button.
///
/// A glass button is as high as its label, and symbols differ: "…" made a button two thirds as high as the one with a
/// text beside it. This has the height of a line of text.
public struct ButtonSymbol: View {
    let name: String

    public init(_ name: String) { self.name = name }

    public var body: some View {
        ZStack {
            Text(verbatim: " ").accessibilityHidden(true)
            Image(systemName: name)
        }
    }
}

/// A menu that looks like a `secondaryGlassButton` with a symbol, for a place beside such buttons.
///
/// A menu with a system glass style is a pop-up button that the system draws itself, with a symbol that keeps its
/// size when the workspace is zoomed. So a real button gives this one its looks, and the menu lies invisibly on top.
public struct GlassMenu<Content: View>: View {
    let title: String
    let symbol: String
    let content: Content

    public init(_ title: String, symbol: String = "ellipsis", @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.content = content()
    }

    public var body: some View {
        Button {
        } label: {
            ButtonSymbol(symbol)
        }
        .secondaryGlassButton()
        .focusable(false)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .overlay {
            Menu {
                content
            } label: {
                Color.clear.contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .accessibilityLabel(title)
        }
    }
}

/// Neighbouring custom glass controls rendered (and morphed) as one surface.
public struct GlassControlGroup<Content: View>: View {
    let spacing: CGFloat
    let content: Content

    public init(spacing: CGFloat = Space.s4, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        GlassEffectContainer(spacing: spacing) {
            HStack(spacing: spacing) { content }
        }
    }
}

/// A floating capsule control above content (e.g. the Phase 4 operation/progress capsule).
public struct FloatingGlassCapsule<Content: View>: View {
    let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        content
            .padding(.horizontal, Space.s6)
            .padding(.vertical, Space.s4)
            .jitGlass(in: Capsule(), interactive: false)
    }
}

/// A floating bar with a subtle semantic tint (the Phase 4 operation banner): tinted Liquid Glass, or an
/// opaque tinted surface under Reduce Transparency. Text on it uses primary/secondary label colors only.
public struct TintedGlassBar<S: InsettableShape>: ViewModifier {
    let shape: S
    let tint: ColorToken
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.jitOpaqueChrome) private var forcedOpaque

    public func body(content: Content) -> some View {
        if reduceTransparency || GlassPolicy.opaqueChrome || forcedOpaque {
            content
                .background(ColorToken.conflictBackground.color, in: shape)
                .hairlineBorder(tint.color.opacity(0.6), in: shape)
        } else {
            content.glassEffect(.regular.tint(tint.color.opacity(0.22)), in: shape)
        }
    }
}

extension View {
    /// Tinted glass for a floating status bar (one per surface, never on rows).
    public func tintedGlassBar<S: InsettableShape>(in shape: S, tint: ColorToken) -> some View {
        modifier(TintedGlassBar(shape: shape, tint: tint))
    }
}
