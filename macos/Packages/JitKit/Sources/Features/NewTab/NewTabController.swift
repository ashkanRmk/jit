import AppKit
import DesignSystem
import SwiftUI

/// A tab's content with a column on its leading side: the toolbar's logotype stands over it and the tabs begin
/// at its edge.
@MainActor
protocol SidebarColumnHost: NSViewController {
    /// The split view whose first divider is the column's edge.
    var splitView: NSSplitView { get }
    /// The column's width in the workspace's points, 0 while it is closed.
    var openSidebarWidth: CGFloat { get }
    /// The tab is shown again; the widths all tabs share may have changed meanwhile.
    func willBecomeVisible()
}

extension NSSplitView {
    /// Where a leading column ends: the position of its divider. macOS 26 floats a sidebar 8 points inside its column,
    /// so there this is more than the width of the sidebar's view.
    func trailingEdge(of column: NSView) -> CGFloat {
        column.isDescendant(of: self) ? column.convert(column.bounds, to: self).maxX : 0
    }
}

/// The New Tab page. It has no sidebar, but an empty column as wide as the one of the repository tabs lies behind
/// the page: the toolbar follows a split view on every tab, and nothing in it moves on a tab switch.
@MainActor
final class NewTabController: NSViewController, SidebarColumnHost {
    private let columns = ColumnsController()
    /// A sidebar, because the toolbar draws a line beside any other kind of column.
    private let column = NSSplitViewItem(sidebarWithViewController: EmptyPaneController())
    private let layout: LayoutState
    private let page: NSView

    init(model: AppModel, actions: NewTabActions) {
        layout = model.layout
        let page = WorkspaceHostingView(rootView: NewTabView(model: model, actions: actions))
        page.sizingOptions = []
        self.page = page
        super.init(nibName: nil, bundle: nil)
        let split = CoveredSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        columns.splitView = split
        column.canCollapse = false
        columns.addSplitViewItem(column)
        columns.addSplitViewItem(NSSplitViewItem(viewController: EmptyPaneController()))
        addChild(columns)
        columns.onResize = { [weak self] in self?.applyWidth() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var splitView: NSSplitView { columns.splitView }
    var openSidebarWidth: CGFloat { splitView.trailingEdge(of: column.viewController.view) }

    override func loadView() {
        view = NSView()
        for child in [columns.view, page] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
            NSLayoutConstraint.activate([
                child.topAnchor.constraint(equalTo: view.topAnchor),
                child.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                child.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            ])
        }
    }

    func willBecomeVisible() { applyWidth() }

    override func viewWillLayout() {
        super.viewWillLayout()
        applyWidth()
    }

    private func applyWidth() {
        let available = view.bounds.width - splitView.dividerThickness
        guard available > 0 else { return }
        let edge = LayoutState.fitted(sidebar: layout.sidebarWidth, inspector: nil, available: available).sidebar
        // The thickness is the view's, without the room the system leaves around it.
        let view = column.viewController.view
        let width = edge - max(0, splitView.trailingEdge(of: view) - view.frame.width)
        guard column.minimumThickness != width || column.maximumThickness != width else { return }
        // The smaller limit first: a minimum above the maximum is refused.
        if width < column.minimumThickness { column.minimumThickness = width }
        column.maximumThickness = width
        column.minimumThickness = width
    }
}

private final class ColumnsController: NSSplitViewController {
    var onResize: (() -> Void)?

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        onResize?()
    }
}

private final class EmptyPaneController: NSViewController {
    override func loadView() { view = NSView() }
}

/// Lies behind the page: nothing to see and nothing to drag.
private final class CoveredSplitView: NSSplitView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func resetCursorRects() {}
}
