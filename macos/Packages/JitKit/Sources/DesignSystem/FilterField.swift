import SwiftUI

/// The field above a list that narrows it down.
///
/// Not a system search or text field: their background and prompt are blended with the panel's glass by the window
/// server, which the workspace zoom breaks at some window sizes (the field turns black).
public struct FilterField: View {
    public static let height: CGFloat = 24

    private let label: String
    private let prompt: String
    @Binding private var text: String
    private let isFocused: FocusState<Bool>.Binding

    /// - Parameters:
    ///   - label: What VoiceOver reads.
    ///   - prompt: Short enough for the narrowest panel.
    public init(_ label: String, prompt: String, text: Binding<String>, isFocused: FocusState<Bool>.Binding) {
        self.label = label
        self.prompt = prompt
        _text = text
        self.isFocused = isFocused
    }

    public var body: some View {
        HStack(spacing: Space.s3) {
            Image(systemName: "magnifyingglass")
                .zoomedLabel()
                .foregroundStyle(.token(.textSecondary))
                .accessibilityHidden(true)
            TextField(label, text: $text, prompt: .prompt(prompt))
                .textFieldStyle(.plain)
                .focused(isFocused)
                .onExitCommand {
                    if text.isEmpty { isFocused.wrappedValue = false } else { text = "" }
                }
                .accessibilityLabel(label)
                .zoomedField()
            if !text.isEmpty {
                CloseButton("Clear filter", size: .small) { text = "" }
            }
        }
        .padding(.leading, Space.s4)
        .padding(.trailing, Space.s2)
        // The button that clears the text is higher than the text: the field keeps its height without it.
        .frame(height: Self.height)
        .background(ColorToken.stateHover.color, in: Capsule())
        .overlay(Capsule().strokeBorder(isFocused.wrappedValue ? Selection.edge : .clear, lineWidth: Border.emphasis))
        .contentShape(Capsule())
        .onTapGesture { isFocused.wrappedValue = true }
    }
}

extension Text {
    /// The prompt of a text field in a panel, in a color of its own: the system's is blended with the glass.
    @MainActor public static func prompt(_ text: String) -> Text { Text(text).foregroundStyle(.token(.textTertiary)) }
}
