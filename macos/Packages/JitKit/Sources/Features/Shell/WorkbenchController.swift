import AppKit
import DesignSystem
import GitCore
import Services
import SwiftUI

/// Actions the workbench views trigger; provided by the window controller.
struct WorkbenchActions {
    var locate: () -> Void
    var removeTab: () -> Void
    var retry: () -> Void
    var revealInFinder: () -> Void
    var openInTerminal: () -> Void
}

/// The three-region workbench (design §3.3): branch navigator on the system glass sidebar, the commit
/// graph (opaque content), and the commit inspector. Widths are global (`LayoutState`); collapse flags belong to the tab.
@MainActor
final class WorkbenchController: NSSplitViewController, SidebarColumnHost {
    let tab: TabModel
    let session: RepositorySession
    let model: AppModel
    private let actions: WorkbenchActions
    private var sidebarItem: NSSplitViewItem?
    private var inspectorItem: NSSplitViewItem?
    private(set) var graph: GraphViewController?
    private(set) var navigator: NavigatorViewController?
    let inspectorModel = InspectorModel()
    lazy var diffModel = DiffViewModel(session: session)
    lazy var diffController = DiffViewController(model: diffModel)
    lazy var blameModel = BlameModel(session: session)
    lazy var blameController = BlameViewController(model: blameModel)
    lazy var operations = OperationsController(session: session, model: model)
    lazy var reflogModel = ReflogModel(session: session)
    private var needsWidthRestore = true
    /// The workbench's width the panels were last fitted to.
    private var fittedWidth: CGFloat = 0
    private var isApplyingWidths = false
    /// An open/close animation of a panel is running: its frames are not user choices.
    private var isAnimatingPanel = false
    /// The sidebar was open when a diff took the centre: it closes for the diff and comes back with the graph.
    private var sidebarClosedForDiff = false

    init(tab: TabModel, session: RepositorySession, model: AppModel, actions: WorkbenchActions) {
        self.tab = tab
        self.session = session
        self.model = model
        self.actions = actions
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var isSidebarCollapsed: Bool { sidebarItem?.isCollapsed ?? true }
    var sidebarWidth: CGFloat { sidebarItem.map { splitView.trailingEdge(of: $0.viewController.view) } ?? 0 }
    var openSidebarWidth: CGFloat { isSidebarCollapsed ? 0 : sidebarWidth }
    /// Sidebar collapsed/expanded or resized (the toolbar's tab strip re-measures).
    var onSidebarGeometryChange: (() -> Void)?
    var isInspectorCollapsed: Bool { inspectorItem?.isCollapsed ?? true }

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.dividerStyle = .thin
        splitView.isVertical = true

        let navigator = NavigatorViewController(tab: tab, model: model)
        let graph = GraphViewController(session: session, tab: tab, model: model)
        connect(graph: graph, navigator: navigator)
        navigator.graph = graph
        self.graph = graph
        self.navigator = navigator

        let sidebar = NSSplitViewItem(sidebarWithViewController: navigator)
        sidebar.minimumThickness = PanelMetrics.sidebarMin
        sidebar.maximumThickness = PanelMetrics.sidebarMax
        sidebar.canCollapse = true
        sidebar.isCollapsed = tab.sidebarCollapsed

        let main = NSSplitViewItem(
            viewController: MainPaneController(
                graph: graph, session: session, tab: tab, actions: actions, diffModel: diffModel,
                diffController: diffController, blameModel: blameModel, blameController: blameController,
                operations: operations, reflogModel: reflogModel, inspectorModel: inspectorModel,
                showInspector: { [weak self] in self?.setInspectorCollapsed(false) }))
        main.minimumThickness = PanelMetrics.mainMin

        let inspector = NSSplitViewItem(
            inspectorWithViewController: makeInspectorController())
        inspector.minimumThickness = PanelMetrics.inspectorMin
        inspector.maximumThickness = PanelMetrics.inspectorMax
        inspector.canCollapse = true
        // The inspector opens with a selection and closes without one (design-system.md, Inspector); a
        // fresh tab has nothing selected, so it starts closed whatever the last session left.
        inspector.isCollapsed = true

        addSplitViewItem(sidebar)
        addSplitViewItem(main)
        addSplitViewItem(inspector)
        sidebarItem = sidebar
        inspectorItem = inspector
        observeDiffFocus()
    }

    /// A diff in the centre needs the room: the sidebar closes while it is open and returns when it closes
    /// (0.0.3). The inspector — the file list — stays. The tab's saved sidebar state is not touched.
    private func observeDiffFocus() {
        withObservationTracking {
            _ = diffModel.isFocused
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.applyDiffFocus()
                self?.observeDiffFocus()
            }
        }
    }

    private func applyDiffFocus() {
        guard let sidebarItem else { return }
        if diffModel.isFocused {
            guard !sidebarItem.isCollapsed, !sidebarClosedForDiff else { return }
            sidebarClosedForDiff = true
            setSidebarCollapsed(true)
        } else if sidebarClosedForDiff {
            sidebarClosedForDiff = false
            if sidebarItem.isCollapsed { setSidebarCollapsed(false) }
        }
    }

    /// Not animated: the diff that takes the room appears with its own fade.
    private func setSidebarCollapsed(_ collapsed: Bool) {
        guard let sidebarItem, sidebarItem.isCollapsed != collapsed else { return }
        sidebarItem.isCollapsed = collapsed
        if !collapsed { applyWidths() }
    }

    /// Graph ↔ navigator ↔ inspector (design §3.4–§3.5).
    private func connect(graph: GraphViewController, navigator: NavigatorViewController) {
        let inspector = inspectorModel
        let workingDirectory = WorkingDirectoryModel(session: session)
        inspector.workingDirectory = workingDirectory
        let composer = CommitComposerModel(session: session, profiles: model.profiles, drafts: model.commitDrafts)
        composer.onCommitted = { [weak graph] hex in
            if let oid = ObjectID(hex: hex) { graph?.select(oid: oid) }
        }
        workingDirectory.composer = composer
        inspector.diff = diffModel
        inspector.diffController = diffController
        inspector.avatars = model.avatars
        let diff = diffModel
        diff.onCloseRequest = { [weak inspector] in inspector?.closeDiff() }
        // "Stage File" / "Unstage File" in the diff's own bar.
        diff.onStageFile = { [weak workingDirectory, weak diff] path, stage in
            workingDirectory?.setStaged(stage, path: path)
            // The file moved to the other section: keep showing it there.
            diff?.open(stage ? .staged(path: path, renamedFrom: nil) : .unstaged(path: path))
        }
        let blame = blameModel
        blame.revealCommit = { [weak graph, weak blame] oid in
            blame?.close()
            graph?.select(oid: oid)
        }
        // Every cross-model closure captures weakly: the models reference each other through these closures,
        // and a strong capture closes a cycle that outlives the tab (P6.6, ClosedTabDeallocatesTests).
        workingDirectory.openBlame = { [weak blame] path in blame?.open(path: path, revision: nil) }
        inspector.openBlame = { [weak blame] path, oid in blame?.open(path: path, revision: oid) }
        diff.onBlame = { [weak blame] path, oid in blame?.open(path: path, revision: oid) }
        let operations = self.operations
        operations.showReflog = { [weak self] in
            guard let self else { return }
            self.diffModel.close()
            self.blameModel.close()
            guard self.operations.resolver == nil, self.operations.interactiveRebase == nil else { return }
            self.reflogModel.open()
        }
        reflogModel.onSelect = { [weak self, weak inspector] oid in
            guard let self else { return }
            inspector?.handle = self.session.repository
            inspector?.show(selection: [oid], wip: false)
            self.setInspectorCollapsed(false)
        }
        graph.operations = operations
        navigator.operations = operations
        operations.selectCommit = { [weak graph] oid in graph?.select(oid: oid) }
        operations.inspectCommit = { [weak self, weak inspector] oid in
            inspector?.show(selection: [oid], wip: false)
            self?.setInspectorCollapsed(false)
        }
        observeStashes(navigator: navigator)
        observeWorktrees(navigator: navigator)
        session.loadStashes()
        operations.showWorkingDirectory = { [weak graph] in _ = graph?.selectWorkingDirectory() }
        workingDirectory.openDiff = { [weak diff, weak operations] file in
            guard let file else {
                diff?.close()
                return
            }
            switch file.section {
            case .unstaged: diff?.open(.unstaged(path: file.path))
            case .staged:
                diff?.open(.staged(path: file.path, renamedFrom: file.change == .renamed ? file.originalPath : nil))
            case .conflicts:
                diff?.close()
                operations?.openConflict(path: file.path)
            }
        }
        workingDirectory.closeDiff = { [weak diff] in
            guard let diff, diff.target != nil else { return false }
            diff.requestClose()
            return true
        }
        workingDirectory.openFileHistory = { [weak graph] path in
            graph?.showFileHistory(path: path, isDirectory: false)
        }
        graph.actions.selectionChanged = { [weak self, weak graph, weak inspector] model in
            inspector?.show(selection: graph?.compareOrder(model.selection) ?? model.selection, wip: model.wipSelected)
            self?.setInspectorCollapsed(model.selection.isEmpty && !model.wipSelected)
        }
        let blameForRefs = blameModel
        graph.actions.refsChanged = {
            [weak graph, weak navigator, weak inspector, weak blameForRefs, weak operations] refs in
            navigator?.update(refs: refs)
            navigator?.repository = graph?.history?.repository
            inspector?.handle = graph?.history?.repository
            blameForRefs?.handle = graph?.history?.repository
            inspector?.refs = refs
            inspector?.format = refs.format
            operations?.refs = refs
        }
        graph.actions.escapeUnhandled = { [weak self] in self?.setInspectorCollapsed(true) }
        // Esc with a diff open closes the diff only — the selection and the inspector stay (0.0.3).
        graph.actions.interceptEscape = { [weak diff] in
            guard let diff, diff.target != nil else { return false }
            diff.requestClose()
            return true
        }
        graph.actions.showInNavigator = { [weak self, weak navigator] fullName in
            if let sidebar = self?.sidebarItem, sidebar.isCollapsed { sidebar.isCollapsed = false }
            navigator?.reveal(fullName: fullName)
        }
        inspector.selectCommit = { [weak graph] oid in graph?.select(oid: oid) }
        inspector.showFileHistory = { [weak graph] path, isDirectory in
            graph?.showFileHistory(path: path, isDirectory: isDirectory)
        }
        navigator.actions = NavigatorViewController.Actions(
            showInGraph: { [weak graph] oid in graph?.select(oid: oid) },
            solo: { [weak graph] name in graph?.solo(name) },
            togglePin: { [weak graph] name in graph?.togglePin(name) },
            isPinned: { [weak graph] name in graph?.viewModel.pinned.contains(name) ?? false })
    }

    /// Stash list changes (FSEvents on refs/stash → session) rebuild the navigator's Stashes section.
    private func observeStashes(navigator: NavigatorViewController) {
        withObservationTracking {
            _ = session.stashes
        } onChange: { [weak self, weak navigator] in
            Task { @MainActor in
                guard let self, let navigator else { return }
                navigator.update(stashes: self.session.stashes)
                self.observeStashes(navigator: navigator)
            }
        }
    }

    private func observeWorktrees(navigator: NavigatorViewController) {
        navigator.update(worktrees: session.worktrees, failed: session.worktreeError != nil)
        withObservationTracking {
            _ = session.worktrees
            _ = session.worktreeError
        } onChange: { [weak self, weak navigator] in
            Task { @MainActor in
                guard let self, let navigator else { return }
                self.observeWorktrees(navigator: navigator)
            }
        }
    }

    private func makeInspectorController() -> NSViewController {
        let controller = NSViewController()
        let root = NSView()
        let host = WorkspaceHostingView(rootView: CommitInspectorView(model: inspectorModel))
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(host)
        // Keep the inspector's contents below native window chrome at every workspace scale.
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            host.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            host.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        controller.view = root
        return controller
    }

    /// Called when the tab is shown again (its view stays in the hierarchy while hidden); widths are shared
    /// with other tabs and may have changed.
    func willBecomeVisible() {
        if !needsWidthRestore { applyWidths() }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard view.window != nil, view.bounds.width > 0 else { return }
        // The split view squeezes the panels when the window or a larger zoom leaves too little room, and does
        // not give the width back afterwards.
        if needsWidthRestore || abs(view.bounds.width - fittedWidth) > 0.5 {
            needsWidthRestore = false
            applyWidths()
        }
    }

    /// A new repository tab takes the widths the user last chose in any tab (0.0.4: the first layout pass can
    /// run before the split view has its final size, which left a new tab at the default widths).
    override func viewDidAppear() {
        super.viewDidAppear()
        needsWidthRestore = false
        applyWidths()
    }

    /// Applies the shared widths (another tab may have changed them).
    /// Only dividers that are off move. Restoring on every show (it used to re-arm in `viewWillAppear`) called
    /// `setPosition` on every tab switch: ≈ 190 main-thread samples over 40 switches in the multi-tab trace,
    /// now 0 (switch latency itself is bound by toolbar/SwiftUI layout).
    private func applyWidths() {
        isApplyingWidths = true
        defer { isApplyingWidths = false }
        fittedWidth = view.bounds.width
        let divider = splitView.dividerThickness
        let open = splitViewItems.filter { !$0.isCollapsed }.count
        let widths = LayoutState.fitted(
            sidebar: isSidebarCollapsed ? nil : model.layout.sidebarWidth,
            inspector: isInspectorCollapsed ? nil : model.layout.inspectorWidth,
            available: splitView.bounds.width - divider * CGFloat(max(0, open - 1)))
        // On the pixels of the zoom level, or a divider half a point off (one pixel of a Retina display) would stay.
        func place(_ position: CGFloat, divider index: Int) {
            let position = splitView.pixelAligned(position)
            let edge = splitView.trailingEdge(of: splitViewItems[index].viewController.view)
            guard abs(edge - position) > 0.5 / splitView.devicePixelsPerPoint else { return }
            splitView.setPosition(position, ofDividerAt: index)
        }
        if !isSidebarCollapsed { place(widths.sidebar, divider: 0) }
        if let inspectorItem, !inspectorItem.isCollapsed {
            place(splitView.bounds.width - widths.inspector - divider, divider: 1)
        }
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        onSidebarGeometryChange?()
        // Collapse/expand also resizes the subviews; record per-tab flags here (no KVO needed).
        if let sidebarItem, sidebarItem.isCollapsed != tab.sidebarCollapsed, !sidebarClosedForDiff {
            collapseChanged(sidebar: sidebarItem.isCollapsed)
        }
        if let inspectorItem, inspectorItem.isCollapsed != tab.inspectorCollapsed {
            collapseChanged(inspector: inspectorItem.isCollapsed)
        }
        // Only the user dragging a divider changes the stored width, and only that divider's panel: not window
        // resizes, restores or the collapse animations, which also report a divider index. Recording those
        // saved the inspector at its minimum (or whatever a tab was squeezed to), so tabs disagreed.
        guard !isApplyingWidths, !isAnimatingPanel, !needsWidthRestore, Self.isDividerDrag,
            let divider = notification.userInfo?["NSSplitViewDividerIndex"] as? Int
        else { return }
        if divider == 0, !isSidebarCollapsed {
            model.layout.sidebarWidth = sidebarWidth
        } else if divider == 1, let inspectorItem, !inspectorItem.isCollapsed {
            model.layout.inspectorWidth = inspectorItem.viewController.view.frame.width
        } else {
            return
        }
        model.scheduleSave()
    }

    /// The split view's divider tracking loop runs on mouse-dragged events.
    private static var isDividerDrag: Bool {
        guard let event = NSApp.currentEvent else { return false }
        return event.type == .leftMouseDragged || event.type == .leftMouseDown
    }

    private func collapseChanged(sidebar: Bool? = nil, inspector: Bool? = nil) {
        if let sidebar { tab.sidebarCollapsed = sidebar }
        if let inspector { tab.inspectorCollapsed = inspector }
        model.scheduleSave()
    }

    /// The tab closed (or was suspended): detach hosted views that capture their controllers (P6.6).
    func tearDown() {
        reflogModel.close()
        graph?.tearDown()
        navigator?.tearDown()
        diffController.tearDown()
    }

    // MARK: Pane focus (⌥⌘← / ⌥⌘→, design §3.2)

    /// Visible panes in focus order: sidebar → main (graph, working directory, diff) → inspector.
    private var focusPanes: [NSView] {
        splitViewItems.filter { !$0.isCollapsed }.map(\.viewController.view)
    }

    /// Moves keyboard focus to the first focusable view of the next (or previous) visible pane.
    func cycleFocus(forward: Bool) {
        guard let window = view.window else { return }
        let panes = focusPanes
        guard !panes.isEmpty else { return }
        let responder = window.firstResponder as? NSView
        let current = panes.firstIndex { pane in responder.map { $0 === pane || $0.isDescendant(of: pane) } ?? false }
        var index = current.map { forward ? $0 + 1 : $0 - 1 } ?? (forward ? 0 : panes.count - 1)
        for _ in 0..<panes.count {
            index = (index + panes.count) % panes.count
            if let target = Self.firstFocusable(in: panes[index]) {
                window.makeFirstResponder(target)
                return
            }
            index += forward ? 1 : -1
        }
    }

    private static func firstFocusable(in view: NSView) -> NSView? {
        if !view.isHiddenOrHasHiddenAncestor, view.canBecomeKeyView, view.acceptsFirstResponder,
            !(view is NSButton)
        {
            return view
        }
        for subview in view.subviews {
            if let found = firstFocusable(in: subview) { return found }
        }
        return nil
    }

    /// System collapse animation; instant with Reduce Motion.
    override func toggleSidebar(_ sender: Any?) {
        // The user took over: the sidebar no longer follows the diff.
        sidebarClosedForDiff = false
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let sidebarItem {
            sidebarItem.isCollapsed.toggle()
        } else {
            super.toggleSidebar(sender)
        }
    }

    /// Open at the saved width in one layout pass; animating the graph's width caused visible stalls.
    func setInspectorCollapsed(_ collapsed: Bool) {
        guard let inspectorItem, inspectorItem.isCollapsed != collapsed else { return }
        isAnimatingPanel = true
        inspectorItem.isCollapsed = collapsed
        if !collapsed { applyWidths() }
        isAnimatingPanel = false
    }

    /// Esc anywhere in the workbench that nothing closer handled (search fields, sheets and the graph's own
    /// modes come first): clear the selection, which closes the inspector; or close a manually opened one.
    override func cancelOperation(_ sender: Any?) {
        // An open diff covers the graph: Esc returns to the graph first.
        if diffModel.target != nil {
            diffModel.requestClose()
            return
        }
        if reflogModel.isOpen { reflogModel.close(); return }
        if graph?.clearSelection() == true { return }
        setInspectorCollapsed(true)
    }

    /// Through `setInspectorCollapsed`, so a reopened inspector settles on the shared width too.
    override func toggleInspector(_ sender: Any?) {
        guard let inspectorItem else { return }
        setInspectorCollapsed(!inspectorItem.isCollapsed)
    }
}

/// The main region: the graph, with the repository's error / first-load state over it.
@MainActor
final class MainPaneController: NSViewController {
    let graph: GraphViewController
    let session: RepositorySession
    let tab: TabModel
    let actions: WorkbenchActions
    let diffModel: DiffViewModel
    let diffController: DiffViewController
    let blameModel: BlameModel
    let blameController: BlameViewController
    let operations: OperationsController
    let reflogModel: ReflogModel
    let inspectorModel: InspectorModel
    let showInspector: () -> Void
    private let reflogContainer = NSView()
    private var reflogController: WorkspaceHostingController<ReflogView>?
    private var reflogWasInactive = false
    private let focusContainer = NSView()
    private let blameContainer = NSView()
    private let resolverContainer = NSView()
    private weak var stateOverlay: NSView?
    private var resolverController: ResolverViewController?
    private var rebaseEditorController: RebaseEditorController?
    private weak var displayedRebaseEditor: RebaseEditorModel?

    init(
        graph: GraphViewController, session: RepositorySession, tab: TabModel, actions: WorkbenchActions,
        diffModel: DiffViewModel, diffController: DiffViewController, blameModel: BlameModel,
        blameController: BlameViewController, operations: OperationsController, reflogModel: ReflogModel,
        inspectorModel: InspectorModel, showInspector: @escaping () -> Void
    ) {
        self.operations = operations
        self.reflogModel = reflogModel
        self.inspectorModel = inspectorModel
        self.showInspector = showInspector
        self.blameModel = blameModel
        self.blameController = blameController
        self.graph = graph
        self.session = session
        self.tab = tab
        self.actions = actions
        self.diffModel = diffModel
        self.diffController = diffController
        super.init(nibName: nil, bundle: nil)
    }

    private func observeReflog() {
        withObservationTracking {
            _ = reflogModel.isOpen
            _ = session.lifecycle
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.session.lifecycle != .active {
                    self.reflogModel.cancelReads()
                    self.reflogWasInactive = true
                } else if self.reflogWasInactive {
                    self.reflogWasInactive = false
                    if self.reflogModel.isOpen { self.reflogModel.reload() }
                }
                let open = self.reflogModel.isOpen
                let wasOpen = !self.reflogContainer.isHidden
                self.reflogContainer.isHidden = !open
                self.graph.view.isHidden = open
                if wasOpen && !open { self.graph.actions.selectionChanged(self.graph.viewModel) }
                if !open, let window = self.view.window, let responder = window.firstResponder as? NSView,
                    responder.isDescendant(of: self.reflogContainer)
                {
                    window.makeFirstResponder(self.graph.tableView)
                }
                self.observeReflog()
            }
        }
    }

    /// The error / first-load overlay is hidden once the repository is open, so it never intercepts clicks
    /// meant for the graph or its command bar (an empty WorkspaceHostingView still hit-tests to itself).
    private func observeOverlay() {
        withObservationTracking {
            stateOverlay?.isHidden = session.error == nil && session.info != nil && session.status != nil
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeOverlay() }
        }
    }

    /// The conflict resolver covers the graph area (design §3.8) while open.
    private func observeResolver() {
        withObservationTracking {
            _ = operations.resolver
            _ = operations.interactiveRebase
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.applyResolver()
                self?.observeResolver()
            }
        }
    }

    private func applyResolver() {
        let model = operations.resolver
        if resolverController?.model !== model {
            resolverController?.view.removeFromSuperview()
            resolverController?.removeFromParent()
            resolverController = nil
            if let model {
                let controller = ResolverViewController(model: model)
                addChild(controller)
                let view = controller.view
                view.frame = resolverContainer.bounds
                view.autoresizingMask = [.width, .height]
                resolverContainer.addSubview(view)
                resolverController = controller
            }
        }
        let editor = operations.interactiveRebase
        if displayedRebaseEditor !== editor {
            rebaseEditorController?.view.removeFromSuperview()
            rebaseEditorController?.removeFromParent()
            rebaseEditorController = nil
            displayedRebaseEditor = editor
            if let editor {
                let controller = RebaseEditorController(model: editor, operations: operations)
                addChild(controller)
                controller.view.frame = resolverContainer.bounds
                controller.view.autoresizingMask = [.width, .height]
                resolverContainer.addSubview(controller.view)
                rebaseEditorController = controller
                controller.focusList()
            }
        }
        rebaseEditorController?.view.isHidden = model != nil
        resolverContainer.isHidden = model == nil && editor == nil
        if model != nil { view.window?.makeFirstResponder(resolverController?.view) }
    }

    /// External edits while the resolver is open: re-check the file after every status refresh.
    private func observeRefreshes() {
        withObservationTracking {
            _ = session.refreshCount
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.operations.resolver?.checkDisk()
                self?.observeRefreshes()
            }
        }
    }

    /// Blame covers the graph area (design §3.5) while open; Esc or the close button returns.
    private func observeBlame() {
        withObservationTracking {
            _ = blameModel.isOpen
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.applyBlame()
                self?.observeBlame()
            }
        }
    }

    private func applyBlame() {
        let open = blameModel.isOpen
        blameContainer.isHidden = !open
        if open {
            if blameController.view.superview !== blameContainer {
                let view = blameController.view
                view.frame = blameContainer.bounds
                view.autoresizingMask = [.width, .height]
                blameContainer.addSubview(view)
            }
            view.window?.makeFirstResponder(blameController.codeView)
        }
    }

    /// An open diff covers the graph area (0.0.2; it used to open under the file list in the inspector):
    /// 200 ms fade in, instant with Reduce Motion. Esc or its close button returns to the graph.
    private func observeFocus() {
        withObservationTracking {
            _ = diffModel.isFocused
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.applyFocus()
                self?.observeFocus()
            }
        }
    }

    private func applyFocus() {
        let focused = diffModel.isFocused
        let instant = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if focused {
            // Another file of the same commit: the diff is already showing, nothing to animate.
            guard focusContainer.isHidden else { return }
            let view = diffController.view
            if view.superview !== focusContainer {
                view.removeFromSuperview()
                view.frame = focusContainer.bounds
                view.autoresizingMask = [.width, .height]
                focusContainer.addSubview(view)
            }
            focusContainer.isHidden = false
            focusContainer.alphaValue = instant ? 1 : 0
            if !instant {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = MotionToken.panel.duration
                    focusContainer.animator().alphaValue = 1
                }
            }
        } else if !focusContainer.isHidden {
            focusContainer.isHidden = true
            // Keyboard focus goes back to the graph unless it is somewhere else already (the file list).
            if let window = view.window, let responder = window.firstResponder as? NSView,
                responder.isDescendant(of: focusContainer)
            {
                window.makeFirstResponder(graph.tableView)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        let root = NSView()
        addChild(graph)
        graph.view.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(graph.view)
        let overlay = WorkspaceHostingView(rootView: SessionStateOverlay(session: session, tab: tab, actions: actions))
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.sizingOptions = []
        let reflog = ReflogView(
            model: reflogModel, operations: operations,
            showInGraph: { [weak self] row in
                guard let self else { return }
                self.reflogModel.close()
                self.graph.revealRecoveryCommit(row.oid, unreachable: row.isUnreachable)
            },
            compareWithCurrent: { [weak self] oid in
                guard let self, let hex = self.session.status?.branch.oid, let head = ObjectID(hex: hex) else { return }
                self.inspectorModel.handle = self.session.repository
                self.inspectorModel.compareMode = .direct
                self.inspectorModel.show(selection: [oid, head], wip: false)
                self.showInspector()
            })
        let reflogHost = WorkspaceHostingController(rootView: reflog)
        reflogHost.sizingOptions = []
        addChild(reflogHost)
        reflogController = reflogHost
        reflogContainer.translatesAutoresizingMaskIntoConstraints = false
        reflogContainer.isHidden = !reflogModel.isOpen
        root.addSubview(reflogContainer)
        reflogHost.view.frame = reflogContainer.bounds
        reflogHost.view.autoresizingMask = [.width, .height]
        reflogContainer.addSubview(reflogHost.view)
        observeReflog()
        root.addSubview(overlay)
        stateOverlay = overlay
        observeOverlay()
        focusContainer.translatesAutoresizingMaskIntoConstraints = false
        focusContainer.isHidden = true
        focusContainer.wantsLayer = true
        root.addSubview(focusContainer)
        observeFocus()
        blameContainer.translatesAutoresizingMaskIntoConstraints = false
        blameContainer.isHidden = true
        root.addSubview(blameContainer)
        observeBlame()
        resolverContainer.translatesAutoresizingMaskIntoConstraints = false
        resolverContainer.isHidden = true
        resolverContainer.wantsLayer = true
        root.addSubview(resolverContainer)
        observeResolver()
        observeRefreshes()
        let sheets = WorkspaceHostingView(rootView: OperationSheetsHost(controller: operations))
        sheets.translatesAutoresizingMaskIntoConstraints = false
        sheets.sizingOptions = []
        root.addSubview(sheets)
        NSLayoutConstraint.activate([
            sheets.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sheets.topAnchor.constraint(equalTo: root.topAnchor),
            sheets.widthAnchor.constraint(equalToConstant: 1),
            sheets.heightAnchor.constraint(equalToConstant: 1),
            resolverContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            resolverContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            resolverContainer.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            resolverContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        NSLayoutConstraint.activate([
            blameContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            blameContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            blameContainer.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            blameContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        NSLayoutConstraint.activate([
            focusContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            focusContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            // Below the window toolbar: the diff's own glass chrome must not sit under it.
            focusContainer.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            focusContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        NSLayoutConstraint.activate([
            reflogContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            reflogContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            reflogContainer.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            reflogContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        for view in [graph.view, overlay] {
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                view.topAnchor.constraint(equalTo: root.topAnchor),
                view.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            ])
        }
        view = root
    }
}
