import AppKit
import DesignSystem
import GitCore

/// A checkout's folder and branch share two lines, so either remains readable in a narrow sidebar.
@MainActor
final class WorktreeNavigatorCell: SidebarCellView {
    private let icon = PixelAlignedImageView()
    private let name = PixelAlignedLabel(labelWithString: "")
    private let detail = PixelAlignedLabel(labelWithString: "")

    init() {
        super.init(frame: .zero)
        for child in [icon, name, detail] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        name.lineBreakMode = .byTruncatingMiddle
        detail.lineBreakMode = .byTruncatingMiddle
        detail.font = TypeToken.caption.nsFont
        paint(name, .textPrimary)
        paint(detail, .textSecondary)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Space.s1 + PixelGrid.tieBreak),
            icon.widthAnchor.constraint(equalToConstant: IconSize.md),
            icon.centerYAnchor.constraint(equalTo: name.centerYAnchor),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: Space.s3),
            name.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Space.s4),
            name.centerYAnchor.constraint(
                equalTo: centerYAnchor,
                constant: -(TypeToken.caption.lineHeight + Space.s1) / 2 + PixelGrid.tieBreak),
            detail.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: name.trailingAnchor),
            detail.topAnchor.constraint(equalTo: name.bottomAnchor, constant: Space.s1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(_ worktree: WorktreeInfo, current: Bool) {
        name.stringValue = DisplayText.sanitize(worktree.name)
        name.font = current ? GraphTypography.sidebarEmphasized : GraphTypography.sidebar
        var state: [String] = []
        if current { state.append("current") } else if worktree.isMain { state.append("main") }
        if worktree.locked != nil { state.append("locked") }
        if worktree.prunable != nil { state.append("missing") }
        detail.stringValue = DisplayText.sanitize(([worktree.branchLabel] + state).joined(separator: " · "))
        icon.image = NSImage(
            systemSymbolName: worktree.locked != nil ? "lock" : (current ? "folder.fill" : "folder"),
            accessibilityDescription: nil)
        paint(icon, color: current ? .controlAccentColor : ColorToken.textSecondary.nsColor)
        var tooltip = "\(worktree.path)\n\(worktree.branchLabel)"
        if let reason = worktree.locked { tooltip += "\nLocked: \(reason)" }
        if let reason = worktree.prunable { tooltip += "\nMissing: \(reason)" }
        toolTip = tooltip
        setAccessibilityLabel("Worktree \(worktree.name), \(detail.stringValue), \(worktree.path)")
    }
}
