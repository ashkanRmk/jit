import SwiftUI

extension EnvironmentValues {
    /// The thickness of a hairline: one device pixel, at every workspace zoom and on every display. A fixed half
    /// point is one pixel on Retina only; on other displays SwiftUI rounds it to one pixel or to none, depending
    /// on the zoom and on where the line is.
    fileprivate var hairlineWidth: CGFloat { 1 / max(displayScale, 0.1) }
}

/// A line of one device pixel between two parts of the interface.
public struct Hairline: View {
    let axis: Axis
    let color: Color
    @Environment(\.hairlineWidth) private var width

    /// - Parameter axis: the direction the line runs in.
    public init(_ axis: Axis = .horizontal, color: Color = ColorToken.borderSubtle.color) {
        self.axis = axis
        self.color = color
    }

    public var body: some View {
        color
            .frame(width: axis == .vertical ? width : nil, height: axis == .horizontal ? width : nil)
            .accessibilityHidden(true)
    }
}

private struct HairlineBorder<S: InsettableShape>: ViewModifier {
    let color: Color
    let shape: S
    @Environment(\.hairlineWidth) private var width

    func body(content: Content) -> some View {
        content.overlay(shape.strokeBorder(color, lineWidth: width))
    }
}

extension View {
    /// Outlines the view with one device pixel, inside its edges.
    public func hairlineBorder<S: InsettableShape>(
        _ color: Color = ColorToken.borderSubtle.color, in shape: S
    ) -> some View {
        modifier(HairlineBorder(color: color, shape: shape))
    }
}
