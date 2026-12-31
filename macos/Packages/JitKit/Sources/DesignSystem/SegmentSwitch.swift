import SwiftUI

/// The system's segmented control for workspace content, with labels that follow the zoom.
///
/// A segmented `Picker` draws its labels at 9, 11 or 13 points, by control size, whatever font it is given: above
/// 100 % they stayed small while everything around them grew. The same control takes a font when used directly.
public struct SegmentSwitch<Value: Hashable>: View {
    private let label: String
    private let segments: [(title: String, value: Value)]
    @Binding private var selection: Value
    @Environment(\.workspaceZoomFactor) private var zoom
    @Environment(\.controlSize) private var controlSize

    /// - Parameter label: What VoiceOver reads.
    public init(_ label: String, selection: Binding<Value>, segments: [(title: String, value: Value)]) {
        self.label = label
        self.segments = segments
        _selection = selection
    }

    public var body: some View {
        SegmentedControl(
            label: label, titles: segments.map(\.title),
            fontSize: ZoomedControlSize.pointSize(controlSize) * zoom,
            selected: Binding(
                get: { segments.firstIndex { $0.value == selection } ?? -1 },
                set: { if segments.indices.contains($0) { selection = segments[$0].value } })
        )
        .fixedSize()
        .zoomedControl()
    }
}

private struct SegmentedControl: NSViewRepresentable {
    let label: String
    let titles: [String]
    let fontSize: CGFloat
    @Binding var selected: Int

    @MainActor final class Coordinator: NSObject {
        var selected: Binding<Int>

        init(_ selected: Binding<Int>) { self.selected = selected }

        @objc func select(_ sender: NSSegmentedControl) { selected.wrappedValue = sender.selectedSegment }
    }

    func makeCoordinator() -> Coordinator { Coordinator($selected) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: titles, trackingMode: .selectOne, target: context.coordinator,
            action: #selector(Coordinator.select(_:)))
        control.segmentDistribution = .fillEqually
        control.borderShape = .roundedRectangle
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selected = $selected
        if control.segmentCount != titles.count { control.segmentCount = titles.count }
        for (index, title) in titles.enumerated() where control.label(forSegment: index) != title {
            control.setLabel(title, forSegment: index)
        }
        control.controlSize = NSControl.ControlSize(context.environment.controlSize)
        if control.font?.pointSize != fontSize { control.font = .systemFont(ofSize: fontSize) }
        if control.selectedSegment != selected { control.selectedSegment = selected }
        control.isEnabled = context.environment.isEnabled
        control.setAccessibilityLabel(label)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        // Not `intrinsicContentSize`: the system rounds that to the pixels the control is on, so it changes with the
        // place. A centered switch was one pixel wider in one place than in the next, and went back and forth.
        nsView.cell?.cellSize
    }
}

extension NSControl.ControlSize {
    fileprivate init(_ size: ControlSize) {
        switch size {
        case .mini: self = .mini
        case .small: self = .small
        case .large: self = .large
        case .extraLarge: self = .extraLarge
        default: self = .regular
        }
    }
}
