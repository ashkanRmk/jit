import DesignSystem
import SwiftUI

/// What the sidebar is filtered by.
@MainActor @Observable
final class SidebarFilter {
    var text = "" {
        didSet { if oldValue != text { onChange?() } }
    }
    @ObservationIgnored var onChange: (() -> Void)?
    /// Counts up to ask the field for keyboard focus.
    private(set) var focusRequests = 0

    func focus() { focusRequests += 1 }
}

/// The filter above the branches.
struct SidebarFilterField: View {
    @Bindable var filter: SidebarFilter
    @FocusState private var isFocused: Bool

    var body: some View {
        FilterField(
            "Filter branches, tags and worktrees", prompt: "Filter branches and tags", text: $filter.text,
            isFocused: $isFocused
        )
        .onChange(of: filter.focusRequests) { isFocused = true }
    }
}
