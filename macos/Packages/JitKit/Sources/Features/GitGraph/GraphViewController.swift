import AppKit
import DesignSystem
import GitCore
import Observation
import Services
import SwiftUI
import os

/// The commit graph (design §3.2, §4.5, ADR-0009): a view-based `NSTableView` whose cells draw with Core
/// Graphics. Only visible rows (+ overscan) exist as views and only they are materialized as strings.
/// Pages append with `insertRows` and no animation, so nothing on screen moves.
@MainActor
final class GraphViewController: NSViewController {
    enum DisplayRow: Equatable {
        case wip
        case commit(Int)
        case footer
    }

    struct Actions {
        var selectionChanged: (GraphViewModel) -> Void = { _ in }
        var showInNavigator: (String) -> Void = { _ in }
        var refsChanged: (RefSnapshot) -> Void = { _ in }
        /// Esc with nothing left to clear in the graph (the workbench closes a manually opened inspector).
        var escapeUnhandled: () -> Void = {}
        /// Esc is offered here first (an open diff closes without touching the selection); `true` = handled.
        var interceptEscape: () -> Bool = { false }
    }

    let session: RepositorySession
    let tab: TabModel
    let model: AppModel
    let viewModel = GraphViewModel()
    var actions = Actions()
    /// Phase 4 write actions (context menus, command bar, banner).
    var operations: OperationsController?

    private(set) var history: HistoryController?
    private let style: GraphStyle
    private let cache = GraphRowCache()
    private let scrollView = NSScrollView()
    let tableView = GraphTableView()
    private var barHost: WorkspaceHostingView<GraphBar>?
    private var overlayHost: WorkspaceHostingView<GraphStateOverlay>?
    private var snapshot: HistorySnapshot = .empty()
    private var rowCount = 0
    private var showsWIP = false
    private var wipLane: UInt16 = 0
    private var showsFooter = false
    private var maxLanes = 1
    private var stashLanes = 0
    private var scannedRows = 0
    private var matchSet = Set<Int32>()
    private var hoveredRow: Int?
    /// Rows whose branch cell shows the ghost label of their line (hovered and selected rows).
    private var ghostRows = Set<Int>()
    /// The widest graph the automatic column width shows, in lanes.
    static let automaticLaneLimit = 10
    private let refsHover = RefsHoverView()
    private var columns = GraphColumnLayout()
    private let columnsMenu = NSMenu()
    private var isLiveScrolling = false
    private var deepSearchTask: Task<Void, Never>?
    private var observers: [any NSObjectProtocol] = []
    private var observationArmed = false
    private var lastQuery: HistoryQuery?
    private var revealedInitialHead = false
    private var pendingReveal: ObjectID?
    private var pendingStashReveal: ObjectID?
    /// The exact pill clicked, so keyboard actions do not choose another branch on the same commit.
    private var selectedRefName: String?

    var selectedRef: GitRef? {
        guard let oid = viewModel.selection.last else { return nil }
        let refs = history?.refs?.refs.filter { $0.commit == oid } ?? []
        return refs.first { $0.fullName == selectedRefName }
            ?? refs.first { $0.isHead } ?? refs.first { $0.kind == .local } ?? refs.first
    }

    var selectedOID: String? { viewModel.selection.last?.hex(snapshot.format) }

    func createTagAtSelection(annotated: Bool = false) {
        guard let oid = selectedOID else { return }
        operations?.newTag(at: oid, label: selectedRef?.shortName ?? String(oid.prefix(7)), annotated: annotated)
    }

    var selectedTagRef: GitRef? {
        if let ref = selectedRef, ref.kind == .tag { return ref }
        guard let oid = viewModel.selection.last else { return nil }
        return history?.refs?.tags.first { $0.commit == oid }
    }

    var hasSelectedTag: Bool {
        guard let oid = viewModel.selection.last else { return false }
        return history?.refs?.tags.contains { $0.commit == oid } == true
    }

    func copySelectedTag() {
        guard let oid = viewModel.selection.last else { return }
        let tag =
            selectedRef.flatMap { $0.kind == .tag ? $0 : nil }
            ?? history?.refs?.refs.first { $0.kind == .tag && $0.commit == oid }
        if let tag { Pasteboard.copy(tag.shortName) }
    }

    func clickedRef(row: Int, doubleClick: Bool) {
        guard row >= 0, case .commit = displayRow(row) else { selectedRefName = nil; return }
        selectedRefName = pillUnderClick(row: row)?.label?.fullName
        guard doubleClick, let name = selectedRefName,
            let ref = history?.refs?.ref(named: name), ref.kind == .local || ref.kind == .remote,
            !session.isBusy
        else { return }
        operations?.checkout(ref: ref)
    }

    private func revealRequestedCommit() {
        if !revealedInitialHead, let head = history?.refs?.head.commit,
            viewModel.solo == nil, viewModel.fileHistory == nil, !viewModel.isSearching
        {
            revealedInitialHead = true
            pendingReveal = head
        }
        if let hex = session.graphRevealCommit, let oid = ObjectID(hex: hex) {
            pendingReveal = oid
            session.graphRevealCommit = nil
        }
        guard let oid = pendingReveal else { return }
        if let index = snapshot.row(for: oid), tableRow(forCommit: index) != nil {
            pendingReveal = nil
            select(oid: oid)
        } else if snapshot.complete {
            // A just-created commit may precede the history refresh. Wait for its new refs/snapshot.
            if history?.refs?.head.commit == oid { pendingReveal = nil }
        } else if history?.isLoading == false {
            Task { [weak self] in
                guard let self else { return }
                await self.history?.loadRows(atLeast: self.snapshot.count + 1_000)
            }
        }
    }

    /// `graph.firstPage`: history start → first rows on screen.
    private var firstPageSignpost: Signposts.Token?

    static let columnRefs = NSUserInterfaceItemIdentifier("refs")
    static let columnGraph = NSUserInterfaceItemIdentifier("graph")
    static let columnSubject = NSUserInterfaceItemIdentifier("subject")
    static let columnAuthor = NSUserInterfaceItemIdentifier("author")
    static let columnDate = NSUserInterfaceItemIdentifier("date")
    static let columnSHA = NSUserInterfaceItemIdentifier("sha")
    static let columnsKey = "graph.columns"

    init(session: RepositorySession, tab: TabModel, model: AppModel) {
        self.session = session
        self.tab = tab
        self.model = model
        style = GraphStyle(density: model.preferences.graphDensity == .compact ? .compact : .comfortable)
        super.init(nibName: nil, bundle: nil)
        cache.onLineLabelsChanged = { [weak self] in self?.refreshGhosts() }
        viewModel.restore(from: tab.ui)
        if let saved = tab.ui[Self.columnsKey] {
            columns = GraphColumnLayout(json: saved)
        } else if let data = model.preferences.graphColumns,
            let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        {
            columns = GraphColumnLayout(json: value)
        }
        let avatars = model.avatars
        style.photo = { [weak avatars] email in avatars?.image(for: email) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    // MARK: - View

    override func loadView() {
        let root = GraphRootView()
        root.wantsLayer = true
        view = root

        configureTable()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = ColorToken.surfaceCanvas.nsColor
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.automaticallyAdjustsContentInsets = true
        root.addSubview(scrollView)

        let overlay = WorkspaceHostingView(rootView: GraphStateOverlay(controller: self))
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.sizingOptions = []
        root.addSubview(overlay)
        overlayHost = overlay

        let bar = WorkspaceHostingView(rootView: GraphBar(controller: self))
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.sizingOptions = [.intrinsicContentSize]
        bar.providesIntrinsicWidth = false
        // The AppKit constraints already keep the bar below the toolbar. SwiftUI must not apply the
        // inherited safe area a second time, especially when the workspace is magnified.
        bar.safeAreaRegions = []
        root.addSubview(bar)
        barHost = bar

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            // The inspector floats over the pane's trailing edge on macOS 26; keep rows clear of it.
            scrollView.trailingAnchor.constraint(equalTo: root.safeAreaLayoutGuide.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: root.safeAreaLayoutGuide.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: root.safeAreaLayoutGuide.trailingAnchor),
            bar.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
        ])

        let center = NotificationCenter.default
        scrollView.contentView.postsBoundsChangedNotifications = true
        observers.append(
            center.addObserver(
                forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: .main
            ) {
                [weak self] _ in MainActor.assumeIsolated { self?.visibleRangeChanged() }
            })
        // A scroll bar that takes room comes and goes with the number of rows, which lays out nothing else.
        scrollView.contentView.postsFrameChangedNotifications = true
        observers.append(
            center.addObserver(
                forName: NSView.frameDidChangeNotification, object: scrollView.contentView, queue: .main
            ) {
                [weak self] _ in MainActor.assumeIsolated { self?.availableWidthChanged() }
            })
        observers.append(
            center.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: scrollView, queue: .main)
            {
                [weak self] _ in MainActor.assumeIsolated { self?.liveScroll(started: true) }
            })
        observers.append(
            center.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scrollView, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.liveScroll(started: false) }
            })
        observers.append(
            center.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: NSWorkspace.shared,
                queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.appearanceChanged() } })
        observers.append(
            center.addObserver(forName: AvatarStore.didLoad, object: model.avatars, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.redrawNodes() }
            })
    }

    /// A picture arrived: the nodes on screen redraw (no reload, no strings rebuilt).
    private func redrawNodes() {
        let visible = tableView.rows(in: tableView.visibleRect)
        let column = tableView.column(withIdentifier: Self.columnGraph)
        guard column >= 0, visible.length > 0 else { return }
        for row in visible.location..<(visible.location + visible.length) {
            tableView.view(atColumn: column, row: row, makeIfNecessary: false)?.needsDisplay = true
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // Rows start below the floating bar and scroll under it.
        let barHeight = barHost?.fittingSize.height ?? 0
        let top = view.pixelAligned(view.safeAreaInsets.top + barHeight)
        if abs(scrollView.contentInsets.top - top) > 0.01 {
            keepingTheTop {
                scrollView.automaticallyAdjustsContentInsets = false
                scrollView.contentInsets = NSEdgeInsets(top: top, left: 0, bottom: 0, right: 0)
            }
        }
        updateGraphColumnWidth()
        fitSubjectColumn()
    }

    /// A list that shows its first row still does so after `change` of the room above it.
    private func keepingTheTop(_ change: () -> Void) {
        let clip = scrollView.contentView
        let wasAtTop = clip.bounds.minY + clip.contentInsets.top < 1.5
        change()
        scrollView.tile()
        guard wasAtTop, clip.bounds.minY != -clip.contentInsets.top else { return }
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: -clip.contentInsets.top))
        scrollView.reflectScrolledClipView(clip)
    }

    private var fittedWidth: CGFloat = 0

    private func availableWidthChanged() {
        if abs(scrollView.contentView.bounds.width - fittedWidth) > 0.5 { fitSubjectColumn() }
    }

    /// The message column takes whatever the others leave. In narrow layouts the
    /// SHA column hides first, then automatic widths narrow. User widths stay fixed; overflow scrolls. Widths set here are layout,
    /// not the user's choice: never persisted.
    private func fitSubjectColumn() {
        guard !isFittingColumns else { return }
        isFittingColumns = true
        defer { isFittingColumns = false }
        let available = scrollView.contentView.bounds.width
        guard available > 0 else { return }
        fittedWidth = available
        var fixed: [GraphColumnLayout.Column: CGFloat] = [:]
        if let graph = tableView.tableColumn(withIdentifier: Self.columnGraph) { fixed[.graph] = graph.width }
        let fitted = columns.fitted(available: available, fixed: fixed)
        var changed = false
        let pixel = 1 / tableView.devicePixelsPerPoint
        // Whole device pixels, or the table rounds them itself. One pixel stays free: the scroll view measures its room
        // in points, and any fraction too much brings up a second scroll bar.
        var rest = available - pixel
        func set(_ column: NSTableColumn, _ width: CGFloat) {
            guard abs(column.width - width) > 0.01 else { return }
            column.width = width
            changed = true
        }
        for column in tableView.tableColumns {
            guard let kind = GraphColumnLayout.Column(rawValue: column.identifier.rawValue) else { continue }
            let hidden = columns.hidden.contains(kind) || fitted.autoHidden.contains(kind)
            if column.isHidden != hidden { column.isHidden = hidden; changed = true }
            guard kind != .subject, !hidden else { continue }
            if kind != .graph, let width = fitted.widths[kind] { set(column, tableView.pixelAligned(width)) }
            rest -= column.width
        }
        if let subject = tableView.tableColumn(withIdentifier: Self.columnSubject) {
            set(subject, max(GraphColumnLayout.Column.subject.minWidth, (rest / pixel + 0.01).rounded(.down) * pixel))
        }
        if changed { invalidateCellDrawing() }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        attachHistoryIfNeeded()
        appearanceChanged()
    }

    /// Rows take a whole number of device pixels at every workspace zoom, so no row starts between two pixels
    /// (which blurs its text). Called again when the pixel grid changes: zoom, or a display with another scale.
    func applyRowHeight() {
        let height = tableView.pixelAligned(style.metrics.rowHeight)
        if tableView.rowHeight != height { tableView.rowHeight = height }
        // The header is one more row above the first: the same rule keeps its titles sharp.
        if let header = tableView.headerView, headerHeight > 0 {
            let aligned = tableView.pixelAligned(headerHeight)
            if header.frame.height != aligned {
                keepingTheTop { header.setFrameSize(NSSize(width: header.frame.width, height: aligned)) }
            }
        }
    }

    /// The system's header height in points, before it is aligned with the pixel grid.
    private var headerHeight: CGFloat = 0

    private func configureTable() {
        tableView.style = .plain
        applyRowHeight()
        tableView.intercellSpacing = .zero
        tableView.usesAutomaticRowHeights = false
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.selectionHighlightStyle = .regular
        tableView.backgroundColor = ColorToken.surfaceCanvas.nsColor
        tableView.gridStyleMask = []
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.headerView = nil
        tableView.dataSource = self
        tableView.delegate = self
        tableView.controller = self
        tableView.setAccessibilityLabel("Commit history")
        tableView.menu = NSMenu()
        tableView.menu?.delegate = self

        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.allowsColumnReordering = true
        tableView.allowsColumnResizing = true
        tableView.allowsColumnSelection = false
        let header = GraphHeaderView()
        columnsMenu.delegate = self
        header.menu = columnsMenu
        headerHeight = header.frame.height
        tableView.headerView = header
        applyRowHeight()
        for kind in columns.order {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(kind.rawValue))
            column.headerCell = GraphHeaderCell(textCell: kind.title)
            column.width = columns.width(kind)
            column.minWidth = kind.minWidth
            column.resizingMask = .userResizingMask
            column.isHidden = columns.hidden.contains(kind)
            column.headerToolTip =
                kind == .graph
                ? "Drag the edge to set the graph's width · Reset Columns sizes it to the branches again"
                : "Drag to reorder · right-click to show or hide columns"
            tableView.addTableColumn(column)
        }
    }

    /// The header's context menu: one checkmark item per column.
    private func buildColumnsMenu() {
        columnsMenu.removeAllItems()
        for kind in GraphColumnLayout.Column.allCases {
            let item = ClosureMenuItem(title: kind.title) { [weak self] in
                guard let self else { return }
                self.columns.setHidden(kind, !self.columns.hidden.contains(kind))
                self.columnsChanged()
            }
            item.state = columns.hidden.contains(kind) ? .off : .on
            if !kind.canHide {
                item.action = nil
                item.target = nil
            }
            columnsMenu.addItem(item)
        }
        columnsMenu.addItem(.separator())
        columnsMenu.addItem(
            ClosureMenuItem(title: "Reset Columns") { [weak self] in
                guard let self else { return }
                self.columns = GraphColumnLayout()
                for (index, kind) in self.columns.order.enumerated() {
                    let current = self.tableView.column(withIdentifier: NSUserInterfaceItemIdentifier(kind.rawValue))
                    if current >= 0, current != index { self.tableView.moveColumn(current, toColumn: index) }
                }
                self.columnsChanged()
            })
    }

    /// Order, visibility or a preferred width changed: persist, re-fit and redraw.
    private func columnsChanged() {
        refsHover.hide(animated: false)
        tab.ui[Self.columnsKey] = columns.json
        model.preferences.graphColumns = try? JSONEncoder().encode(columns.json)
        model.scheduleSave()
        updateGraphColumnWidth()
        fitSubjectColumn()
        redrawVisibleRows()
    }

    /// The branch column's connector reaches the node only when the graph column comes right after it.
    private var refsConnectToGraph: Bool {
        let visible = tableView.tableColumns.filter { !$0.isHidden }.map(\.identifier)
        guard let refs = visible.firstIndex(of: Self.columnRefs) else { return false }
        return refs + 1 < visible.count && visible[refs + 1] == Self.columnGraph
    }

    // MARK: - History

    private func attachHistoryIfNeeded() {
        guard history == nil, let history = session.history else {
            if session.history == nil { observeSessionForHistory() }
            return
        }
        self.history = history
        history.onUpdate = { [weak self] update in self?.historyUpdated(update) }
        lastQuery = viewModel.query
        if history.query != viewModel.query {
            history.setQuery(viewModel.query)
        }
        GraphBenchmark.noteHistoryStart()
        firstPageSignpost = Signposts.begin(Signposts.graphFirstPage)
        history.start()
        if history.snapshot.count > 0 { historyUpdated(.replaced) }
        observeHistoryState()
        observeDensity()
        observeStatus()
    }

    /// The session creates its history controller when the repository opens; attach then.
    private func observeSessionForHistory() {
        withObservationTracking {
            _ = session.history
        } onChange: { [weak self] in
            Task { @MainActor in self?.attachHistoryIfNeeded() }
        }
    }

    private func observeHistoryState() {
        guard let history else { return }
        withObservationTracking {
            _ = history.error
            _ = history.isLoading
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.updatePaneState()
                self?.observeHistoryState()
            }
        }
        updatePaneState()
    }

    /// The WIP row follows the Phase 1 status model.
    private func observeStatus() {
        withObservationTracking {
            _ = session.status
            _ = session.graphRevealCommit
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.updateWIP()
                self?.revealRequestedCommit()
                self?.observeStatus()
            }
        }
        updateWIP()
    }

    func applyQuery() {
        let query = viewModel.query
        guard query != lastQuery else { return }
        lastQuery = query
        viewModel.save(into: &tab.ui)
        model.scheduleSave()
        history?.setQuery(query)
    }

    private func historyUpdated(_ update: HistoryController.Update) {
        guard let history else { return }
        let previous = snapshot
        snapshot = history.snapshot
        cache.update(snapshot: snapshot, refs: history.refs, dropRows: update == .replaced)
        if let refs = history.refs { actions.refsChanged(refs) }
        switch update {
        case .appended(let from):
            scanLanes(from: from)
            if viewModel.isSearching { recomputeMatches(scroll: false) }
            appendRows()
        case .replaced:
            // Match indices belong to the old history: recompute before the table reloads.
            if viewModel.isSearching {
                viewModel.matches = snapshot.search(HistorySearchQuery(viewModel.searchText), refs: history.refs)
                matchSet = Set(viewModel.matches)
            }
            maxLanes = 1
            stashLanes = 0
            scannedRows = 0
            scanLanes(from: 0)
            reloadPreservingSelection(previous: previous)
            if snapshot.count > 0 {
                view.window?.displayIfNeeded()
                GraphBenchmark.noteFirstRows()
                firstRowsShown()
            }
            if viewModel.isSearching { recomputeMatches(scroll: false) }
        case .labels:
            updateWIP()
            redrawVisibleRows()
        }
        updatePaneState()
        if let oid = recoverySelection, snapshot.row(for: oid) != nil {
            recoverySelection = nil
            select(oid: oid)
        }
        revealRequestedCommit()
        revealPendingStash()
        visibleRangeChanged()
        #if DEBUG
            applyDebugLaunchState()
        #endif
    }

    /// The graph column's automatic width follows the widest row of every loaded commit (up to
    /// `automaticLaneLimit` lanes): it can grow when more history loads, and never changes with the scroll
    /// position. A width the user dragged replaces it.
    private func scanLanes(from start: Int) {
        let first = max(0, min(start, scannedRows))
        if first < snapshot.count {
            for index in first..<snapshot.count {
                let row = snapshot.row(index)
                maxLanes = max(maxLanes, Int(row.width))
                if snapshot.stashes[row.oid] != nil { stashLanes = max(stashLanes, Int(row.nodeLane) + 1) }
            }
        }
        if let head = snapshot.headRow, head >= scannedRows {
            let lane = snapshot.row(head).nodeLane
            var prefixWidth = Int(lane) + 1
            var occupied = false
            for index in 0..<head {
                let row = snapshot.row(index)
                prefixWidth = max(prefixWidth, Int(row.width))
                occupied =
                    occupied || row.nodeLane == lane
                    || row.segments.contains {
                        min($0.fromLane, $0.toLane) <= lane && lane <= max($0.fromLane, $0.toLane)
                    }
            }
            wipLane = occupied ? UInt16(clamping: prefixWidth) : lane
        }
        scannedRows = snapshot.count
        updateGraphColumnWidth()
    }

    private func updateGraphColumnWidth() {
        guard let column = tableView.tableColumn(withIdentifier: Self.columnGraph) else { return }
        let metrics = style.metrics
        let limit = max(GraphColumnLayout.Column.graph.minWidth, tableView.bounds.width * metrics.maxGraphShare)
        func automaticWidth(lanes: Int) -> CGFloat {
            let needed = metrics.columnWidth(lanes: min(lanes, Self.automaticLaneLimit))
            return max(GraphColumnLayout.Column.graph.minWidth, min(needed, limit))
        }
        let width: CGFloat
        if let chosen = columns.widths[.graph], !isFlat {
            // Keep stash nodes visible in a graph column that was narrowed before a stash lane appeared.
            width = tableView.pixelAligned(max(chosen, automaticWidth(lanes: stashLanes)))
        } else {
            let lanes = wantsWIP ? max(maxLanes, Int(wipLane) + 1) : maxLanes
            width = tableView.pixelAligned(automaticWidth(lanes: isFlat ? 1 : lanes))
        }
        if abs(column.width - width) > 0.5 {
            let wasFitting = isFittingColumns
            isFittingColumns = true
            column.width = width
            isFittingColumns = wasFitting
            fitSubjectColumn()
        }
    }

    // MARK: - Row mapping

    var isFlat: Bool { viewModel.filterMode == .onlyMatches && viewModel.isSearching }

    func displayRow(_ row: Int) -> DisplayRow? {
        guard row >= 0 else { return nil }
        if isFlat {
            guard row < viewModel.matches.count else { return nil }
            let index = Int(viewModel.matches[row])
            return index < snapshot.count ? .commit(index) : nil
        }
        var index = row
        if showsWIP {
            if index == 0 { return .wip }
            index -= 1
        }
        if index < snapshot.count { return .commit(index) }
        if showsFooter, index == snapshot.count { return .footer }
        return nil
    }

    func tableRow(forCommit index: Int) -> Int? {
        if isFlat { return viewModel.matches.firstIndex(of: Int32(index)) }
        return index + (showsWIP ? 1 : 0)
    }

    private func computeRowCount() -> Int {
        if isFlat { return viewModel.matches.count }
        return (showsWIP ? 1 : 0) + snapshot.count + (showsFooter ? 1 : 0)
    }

    private var wantsWIP: Bool {
        guard let summary = session.status?.summary, !summary.isClean else { return false }
        guard snapshot.headRow != nil || snapshot.count == 0 else {
            // HEAD not in this scope (solo of another branch, file history): no WIP row.
            return false
        }
        guard viewModel.fileHistory == nil, viewModel.solo == nil, !isFlat else { return false }
        return snapshot.count > 0
    }

    private func updateWIP() {
        let wanted = wantsWIP
        guard wanted != showsWIP else {
            if showsWIP {
                tableView.reloadData(forRowIndexes: [0], columnIndexes: IndexSet(0..<tableView.numberOfColumns))
            }
            return
        }
        showsWIP = wanted
        updateGraphColumnWidth()
        rowCount = computeRowCount()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            if wanted {
                tableView.insertRows(at: [0], withAnimation: [])
            } else {
                tableView.removeRows(at: [0], withAnimation: [])
            }
        }
        // Refresh the visible cells along the WIP connection when the row appears or disappears.
        if let head = snapshot.headRow, let last = tableRow(forCommit: head) {
            let visible = tableView.rows(in: tableView.visibleRect)
            let first = max(visible.location, wanted ? 1 : 0)
            let end = min(last + 1, NSMaxRange(visible))
            let column = tableView.column(withIdentifier: Self.columnGraph)
            if first < end, column >= 0 {
                tableView.reloadData(forRowIndexes: IndexSet(first..<end), columnIndexes: [column])
            }
        }
    }

    private func appendRows() {
        let interval = Signposts.begin(Signposts.graphPage)
        let started = ContinuousClock.now
        defer {
            Signposts.end(interval)
            if snapshot.count > 0 { firstRowsShown() }
            GraphBenchmark.appendSamples?.append(GraphBenchmark.ms(ContinuousClock.now - started))
        }
        showsFooter = snapshot.complete && snapshot.count > 0
        let newCount = computeRowCount()
        let oldCount = tableView.numberOfRows
        rowCount = newCount
        if isFlat {
            tableView.reloadData()
            return
        }
        if newCount > oldCount {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                tableView.insertRows(at: IndexSet(oldCount..<newCount), withAnimation: [])
            }
        } else if newCount != oldCount {
            tableView.reloadData()
        }
        if !showsWIP { updateWIP() }
    }

    // MARK: Accessibility rotors (design §3.6)

    enum GraphRotor: String, CaseIterable {
        case refs = "Branches and Tags"
        case merges = "Merge Commits"
        case head = "HEAD"
    }

    /// The next loaded commit (from table row `row`, in `forward` direction) the rotor stops at, as a table row.
    /// Only loaded rows are searched — no history scan from accessibility.
    func rotorRow(_ rotor: GraphRotor, from row: Int?, forward: Bool) -> Int? {
        let count = snapshot.count
        guard count > 0 else { return nil }
        var start = forward ? 0 : count - 1
        if let row, case .commit(let index) = displayRow(row) { start = forward ? index + 1 : index - 1 }
        var index = start
        while index >= 0, index < count {
            let matches: Bool =
                switch rotor {
                case .refs: !cache.labels(for: snapshot.row(index).oid).isEmpty
                case .merges: snapshot.row(index).isMerge
                case .head: snapshot.headRow == index
                }
            if matches { return tableRow(forCommit: index) }
            index += forward ? 1 : -1
        }
        return nil
    }

    /// Breaks the controller → view → hosting view → SwiftUI view → controller cycles of the command bar and the
    /// state overlay, and stops history work. Called once when the tab's workbench is removed for good.
    func tearDown() {
        refsHover.hide(animated: false)
        refsHover.removeFromSuperview()
        barHost?.removeFromSuperview()
        overlayHost?.removeFromSuperview()
        barHost = nil
        overlayHost = nil
        history?.onUpdate = nil
        history = nil
    }

    /// Ends `graph.firstPage` and the tab's `repo.open` once rows are on screen.
    private func firstRowsShown() {
        if let token = firstPageSignpost {
            firstPageSignpost = nil
            Signposts.end(token)
        }
        if let token = tab.openSignpost {
            tab.openSignpost = nil
            Signposts.end(token)
        }
    }

    private func reloadPreservingSelection(previous: HistorySnapshot) {
        // Keep the scroll anchor (first visible commit) and the selection by id, not by row.
        let visible = tableView.rows(in: tableView.visibleRect)
        var anchor: (oid: ObjectID, offset: CGFloat)?
        for row in visible.location..<(visible.location + visible.length) {
            if case .commit(let index) = displayRow(row), index < previous.count {
                let rect = tableView.rect(ofRow: row)
                anchor = (previous.row(index).oid, rect.minY - tableView.visibleRect.minY)
                break
            }
        }
        showsWIP = wantsWIP
        showsFooter = snapshot.complete && snapshot.count > 0
        rowCount = computeRowCount()
        refsHover.hide(animated: false)
        tableView.reloadData()
        restoreSelection()
        if let anchor, let index = snapshot.row(for: anchor.oid), let row = tableRow(forCommit: index) {
            let y = tableView.rect(ofRow: row).minY - anchor.offset
            tableView.scroll(NSPoint(x: 0, y: y))
        }
    }

    private func restoreSelection() {
        var rows = IndexSet()
        if viewModel.wipSelected, showsWIP { rows.insert(0) }
        var kept: [ObjectID] = []
        for oid in viewModel.selection {
            if let index = snapshot.row(for: oid), let row = tableRow(forCommit: index) {
                rows.insert(row)
                kept.append(oid)
            }
        }
        if kept != viewModel.selection {
            viewModel.selection = kept
            actions.selectionChanged(viewModel)
        }
        isSyncingSelection = true
        tableView.selectRowIndexes(rows, byExtendingSelection: false)
        isSyncingSelection = false
    }

    private var isSyncingSelection = false
    private var isFittingColumns = false

    private func redrawVisibleRows() {
        refsHover.hide(animated: false)
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.length > 0 else { return }
        let range = max(0, visible.location - 8)..<min(tableView.numberOfRows, visible.location + visible.length + 8)
        tableView.reloadData(forRowIndexes: IndexSet(range), columnIndexes: IndexSet(0..<tableView.numberOfColumns))
        for row in range {
            let rowView = tableView.rowView(atRow: row, makeIfNecessary: false) as? GraphRowView
            rowView?.isSearchMatch = isMatch(row)
            rowView?.startsAgeGroup = startsAgeGroup(row)
        }
    }

    /// The age tag of a row: set on the first row of each age group ("7 hours ago", "yesterday", …).
    private func timeTag(forRow row: Int) -> String? {
        guard case .commit(let index) = displayRow(row), let display = cache.display(index) else { return nil }
        if row > 0, case .commit(let above) = displayRow(row - 1), let previous = cache.display(above),
            previous.timeBucket == display.timeBucket
        {
            return nil
        }
        return display.timeBucket
    }

    /// The first row starts under the header, which ends with a hairline of its own.
    private func startsAgeGroup(_ row: Int) -> Bool { row > 0 && timeTag(forRow: row) != nil }

    // MARK: - Branch of the line (hovered and selected rows)

    /// Additional branch information while hovered or selected. Actual branch and tag labels keep
    /// their original position and ordering.
    private func ghostLabel(forRow row: Int) -> (label: RefLabel, strength: CGFloat)? {
        let selected = tableView.selectedRowIndexes.contains(row)
        guard selected || row == hoveredRow, case .commit(let index) = displayRow(row),
            let display = cache.display(index), !display.labels.contains(where: \.isBranch),
            let label = cache.lineLabel(above: index), !display.labels.contains(label)
        else { return nil }
        return (label, selected ? RefsCellView.ghostSelected : RefsCellView.ghostHovered)
    }

    private func refreshGhosts() {
        var wanted = Set(tableView.selectedRowIndexes)
        if let hoveredRow { wanted.insert(hoveredRow) }
        let column = tableView.column(withIdentifier: Self.columnRefs)
        guard column >= 0 else { return }
        for row in wanted.union(ghostRows) where row < tableView.numberOfRows {
            guard let cell = tableView.view(atColumn: column, row: row, makeIfNecessary: false) as? RefsCellView
            else { continue }
            let ghost = ghostLabel(forRow: row)
            if cell.content.ghost != ghost?.label || cell.content.ghostStrength != (ghost?.strength ?? 0) {
                cell.content.ghost = ghost?.label
                cell.content.ghostStrength = ghost?.strength ?? 0
            }
        }
        ghostRows = wanted
    }

    private func visibleRangeChanged() {
        let visible = tableView.rows(in: tableView.visibleRect)
        guard let history, visible.length > 0 else { return }
        var last = visible.location + visible.length
        if showsWIP { last -= 1 }
        if !isFlat { history.visibleRowsChanged(lastVisibleRow: max(0, last)) }
    }

    private func liveScroll(started: Bool) {
        isLiveScrolling = started
        if started { refsHover.hide(animated: false) }
        if started, let hoveredRow {
            (tableView.rowView(atRow: hoveredRow, makeIfNecessary: false) as? GraphRowView)?.resetHover()
            self.hoveredRow = nil
            refreshGhosts()
        }
    }

    // MARK: - Appearance & density

    private func appearanceChanged() {
        style.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if style.update(appearance: view.effectiveAppearance) {
            scrollView.backgroundColor = ColorToken.surfaceCanvas.nsColor
            tableView.backgroundColor = ColorToken.surfaceCanvas.nsColor
            redrawVisibleRows()
        }
    }

    func densityChanged() {
        let density: Density = model.preferences.graphDensity == .compact ? .compact : .comfortable
        guard GraphMetrics.forDensity(density) != style.metrics else { return }
        style.metrics = .forDensity(density)
        refsHover.hide(animated: false)
        applyRowHeight()
        updateGraphColumnWidth()
        tableView.reloadData()
        restoreSelection()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        appearanceChanged()
        view.window?.makeFirstResponder(tableView)
    }

    #if DEBUG
        private var appliedDebugState = false

        /// Debug-only launch arguments for repeatable screenshots and real-workflow checks without pointer
        /// automation: `-JitGraphSearch <text>`, `-JitGraphOnlyMatches YES`, `-JitGraphSelectRow <n>`
        /// (`-JitGraphCompareRow <m>` adds a second commit), `-JitGraphSelectWIP YES`.
        private func applyDebugLaunchState() {
            guard !appliedDebugState, snapshot.count > 0 else { return }
            appliedDebugState = true
            let defaults = UserDefaults.standard
            if let search = defaults.string(forKey: "JitGraphSearch") {
                viewModel.searchText = search
                searchTextChanged()
                if defaults.bool(forKey: "JitGraphOnlyMatches") { setFilterMode(.onlyMatches) }
            }
            if defaults.bool(forKey: "JitGraphSelectWIP"), showsWIP {
                viewModel.selection = []
                viewModel.wipSelected = true
                tableView.selectRowIndexes([0], byExtendingSelection: false)
                actions.selectionChanged(viewModel)
            }
            if defaults.object(forKey: "JitGraphSelectRow") != nil {
                let first = defaults.integer(forKey: "JitGraphSelectRow")
                var rows = IndexSet(integer: first)
                if defaults.object(forKey: "JitGraphCompareRow") != nil {
                    rows.insert(defaults.integer(forKey: "JitGraphCompareRow"))
                }
                tableView.selectRowIndexes(rows, byExtendingSelection: false)
                tableView.scrollRowToVisible(first)
            }
            // `-JitGraphHoverRow <n>`: the row's ref labels expanded, as if the pointer were over them.
            if defaults.object(forKey: "JitGraphHoverRow") != nil {
                let row = defaults.integer(forKey: "JitGraphHoverRow")
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(600))
                    guard let self else { return }
                    let column = self.tableView.column(withIdentifier: Self.columnRefs)
                    guard column >= 0, row < self.tableView.numberOfRows else { return }
                    let frame = self.tableView.frameOfCell(atColumn: column, row: row)
                    self.mouseMoved(toRow: row, at: NSPoint(x: frame.midX, y: frame.midY))
                }
            }
        }
    #endif

    // MARK: - Menu commands (responder chain)

    @objc func jitFind(_ sender: Any?) { viewModel.focusSearchToken += 1 }
    @objc func jitFindNext(_ sender: Any?) { nextMatch(forward: true) }
    @objc func jitFindPrevious(_ sender: Any?) { nextMatch(forward: false) }

    @objc func toggleCommandBarLabels(_ sender: Any?) {
        model.preferences.commandBarShowsLabels.toggle()
    }

    @objc func setGraphDensity(_ sender: Any?) {
        guard let raw = (sender as? NSMenuItem)?.representedObject as? String,
            let density = PreferencesStore.GraphDensity(rawValue: raw)
        else { return }
        model.preferences.graphDensity = density
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(jitFindNext(_:)), #selector(jitFindPrevious(_:)):
            return !viewModel.matches.isEmpty
        case #selector(toggleCommandBarLabels(_:)):
            item.state = model.preferences.commandBarShowsLabels ? .on : .off
            return true
        case #selector(setGraphDensity(_:)):
            item.state = (item.representedObject as? String) == model.preferences.graphDensity.rawValue ? .on : .off
            return true
        default:
            return true
        }
    }

    /// Every open graph follows the global density preference.
    private func observeDensity() {
        withObservationTracking {
            _ = model.preferences.graphDensity
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.densityChanged()
                self?.observeDensity()
            }
        }
    }

    // MARK: - Hover

    func mouseMoved(toRow row: Int?, at point: NSPoint? = nil) {
        guard !isLiveScrolling, row != hoveredRow else {
            updateRefsHover(row: row, point: point)
            return
        }
        if let hoveredRow {
            (tableView.rowView(atRow: hoveredRow, makeIfNecessary: false) as? GraphRowView)?.isHovered = false
        }
        hoveredRow = row
        if let row { (tableView.rowView(atRow: row, makeIfNecessary: false) as? GraphRowView)?.isHovered = true }
        refreshGhosts()
        updateRefsHover(row: row, point: point)
    }

    // MARK: - Search

    func searchTextChanged() {
        deepSearchTask?.cancel()
        deepSearchTask = nil
        viewModel.deepSearch = .idle
        viewModel.deepMatches = []
        recomputeMatches(scroll: true)
    }

    private func recomputeMatches(scroll: Bool) {
        let query = HistorySearchQuery(viewModel.searchText)
        let started = ContinuousClock.now
        viewModel.matches = query.isEmpty ? [] : snapshot.search(query, refs: history?.refs)
        Self.log.debug("search \(self.viewModel.matches.count) matches in \(ContinuousClock.now - started)")
        matchSet = Set(viewModel.matches)
        if viewModel.matches.isEmpty {
            viewModel.currentMatch = nil
        } else if scroll || viewModel.currentMatch == nil {
            viewModel.currentMatch = 0
        }
        if isFlat || (viewModel.filterMode == .onlyMatches && !viewModel.isSearching) {
            rowCount = computeRowCount()
            tableView.reloadData()
            updateGraphColumnWidth()
            restoreSelection()
        } else {
            redrawVisibleRows()
        }
        if scroll, let current = viewModel.currentMatch { reveal(match: current) }
    }

    private static let log = Logger(subsystem: "jit.app", category: "graph")

    func setFilterMode(_ mode: GraphViewModel.FilterMode) {
        guard mode != viewModel.filterMode else { return }
        viewModel.filterMode = mode
        updateGraphColumnWidth()
        rowCount = computeRowCount()
        showsWIP = wantsWIP
        showsFooter = snapshot.complete && snapshot.count > 0 && !isFlat
        rowCount = computeRowCount()
        tableView.reloadData()
        restoreSelection()
    }

    func isMatch(_ row: Int) -> Bool {
        guard viewModel.isSearching, !isFlat, case .commit(let index) = displayRow(row) else { return false }
        return matchSet.contains(Int32(index))
    }

    func nextMatch(forward: Bool) {
        guard !viewModel.matches.isEmpty else { return }
        let count = viewModel.matches.count
        let current = viewModel.currentMatch ?? (forward ? -1 : 0)
        let next = ((current + (forward ? 1 : -1)) % count + count) % count
        viewModel.currentMatch = next
        reveal(match: next)
    }

    private func reveal(match: Int) {
        guard match < viewModel.matches.count else { return }
        let index = Int(viewModel.matches[match])
        guard let row = tableRow(forCommit: index) else { return }
        viewModel.select(snapshot.row(index).oid, extending: false)
        isSyncingSelection = true
        tableView.selectRowIndexes([row], byExtendingSelection: false)
        isSyncingSelection = false
        scrollToRow(row)
        actions.selectionChanged(viewModel)
    }

    private func scrollToRow(_ row: Int) {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            tableView.scrollRowToVisible(row)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = MotionToken.panel.duration
                context.allowsImplicitAnimation = true
                tableView.scrollRowToVisible(row)
            }
        }
    }

    /// Continues the search in history not loaded yet (`git log --grep/--author`), streaming ids.
    func searchAllHistory() {
        guard let history, let refs = history.refs else { return }
        let query = HistorySearchQuery(viewModel.searchText)
        guard !query.text.isEmpty || !query.authors.isEmpty else { return }
        deepSearchTask?.cancel()
        viewModel.deepSearch = .running(found: 0)
        viewModel.deepMatches = []
        let stream = history.repository.searchDeep(query, in: history.query, refs: refs)
        deepSearchTask = Task { [weak self] in
            var found = 0
            do {
                for try await oid in stream {
                    guard let self, !Task.isCancelled else { return }
                    found += 1
                    if self.snapshot.row(for: oid) == nil { self.viewModel.deepMatches.append(oid) }
                    if found % 50 == 0 { self.viewModel.deepSearch = .running(found: found) }
                }
                guard let self, !Task.isCancelled else { return }
                self.viewModel.deepSearch = .finished(found: found, limited: found >= 5000)
            } catch {
                guard let self, !Task.isCancelled else { return }
                let message = (error as? GitCoreError)?.summary ?? error.localizedDescription
                self.viewModel.deepSearch = .failed(message)
            }
        }
    }

    func cancelDeepSearch() {
        deepSearchTask?.cancel()
        deepSearchTask = nil
        if case .running(let found) = viewModel.deepSearch {
            viewModel.deepSearch = .finished(found: found, limited: false)
        }
    }

    /// Loads history until the first deep match beyond the loaded rows is present, then selects it.
    func revealFirstDeepMatch() {
        guard let oid = viewModel.deepMatches.first else { return }
        select(oid: oid)
    }

    // MARK: - Selection & navigation

    /// Command bar ▸ changes: selects the working-directory row (scrolled to the top). Returns `false` when
    /// the graph shows no WIP row (clean tree, or HEAD outside the current scope).
    @discardableResult
    func selectWorkingDirectory() -> Bool {
        guard showsWIP, !isFlat else { return false }
        viewModel.selection = []
        viewModel.wipSelected = true
        isSyncingSelection = true
        tableView.selectRowIndexes([0], byExtendingSelection: false)
        isSyncingSelection = false
        scrollToRow(0)
        view.window?.makeFirstResponder(tableView)
        actions.selectionChanged(viewModel)
        return true
    }

    /// Selects a commit by id, loading pages until it appears (asks first beyond 50k rows).
    private var recoverySelection: ObjectID?

    func revealRecoveryCommit(_ oid: ObjectID, unreachable: Bool) {
        viewModel.searchText = ""
        viewModel.filterMode = .highlight
        recomputeMatches(scroll: false)
        if unreachable {
            recoverySelection = oid
            viewModel.recoveryTip = oid.hex(snapshot.format)
            applyQuery()
        } else {
            select(oid: oid)
        }
    }

    func clearRecoveryTip() {
        recoverySelection = nil
        guard viewModel.recoveryTip != nil else { return }
        viewModel.recoveryTip = nil
        applyQuery()
    }

    func select(oid: ObjectID) {
        if let tip = viewModel.recoveryTip, tip != oid.hex(snapshot.format) { clearRecoveryTip() }
        if let index = snapshot.row(for: oid), let row = tableRow(forCommit: index) {
            viewModel.select(oid, extending: false)
            isSyncingSelection = true
            tableView.selectRowIndexes([row], byExtendingSelection: false)
            isSyncingSelection = false
            scrollToRow(row)
            actions.selectionChanged(viewModel)
            return
        }
        guard let history, !snapshot.complete else { return }
        Task { [weak self] in
            var asked = false
            while let self, self.snapshot.row(for: oid) == nil, !self.snapshot.complete, history.error == nil {
                if self.snapshot.count >= 50_000, !asked {
                    asked = true
                    guard self.confirmDeepLoad() else { return }
                }
                let before = self.snapshot.count
                await history.loadRows(atLeast: self.snapshot.count + 10_000)
                // No progress (tab hidden or closed, reader failed): stop instead of spinning.
                if Task.isCancelled || self.snapshot.count == before { return }
            }
            guard let self, self.snapshot.row(for: oid) != nil else { return }
            self.recomputeMatches(scroll: false)
            self.select(oid: oid)
        }
    }

    @discardableResult
    func revealStash(_ oid: ObjectID) -> Bool {
        guard viewModel.query.showsStashes, !isFlat else { return false }
        pendingStashReveal = oid
        revealPendingStash()
        return true
    }

    private func revealPendingStash() {
        guard let oid = pendingStashReveal, snapshot.stashes[oid] != nil else { return }
        pendingStashReveal = nil
        select(oid: oid)
    }

    private func confirmDeepLoad() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Load more history?"
        alert.informativeText =
            "This commit is more than 50,000 commits from the top. Loading that much history takes a moment and more memory."
        alert.addButton(withTitle: "Load History")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func clearModes() {
        // Esc: search, then solo, then compare (design §3.7).
        if viewModel.recoveryTip != nil {
            clearRecoveryTip()
        } else if viewModel.isSearching {
            viewModel.searchText = ""
            searchTextChanged()
        } else if viewModel.solo != nil {
            viewModel.solo = nil
            applyQuery()
        } else if viewModel.fileHistory != nil {
            viewModel.fileHistory = nil
            applyQuery()
        } else if viewModel.selection.count > 1, let last = viewModel.selection.last {
            select(oid: last)
        } else if !clearSelection() {
            // Nothing selected: the workbench closes a manually opened inspector. Clearing a selection
            // closes it through `selectionChanged`.
            actions.escapeUnhandled()
        }
    }

    /// Deselects every row (graph and WIP). Returns false when nothing was selected.
    @discardableResult
    func clearSelection() -> Bool {
        guard !tableView.selectedRowIndexes.isEmpty else { return false }
        tableView.deselectAll(nil)
        return true
    }

    func solo(_ fullName: String) {
        viewModel.solo = fullName
        applyQuery()
    }

    func togglePin(_ fullName: String) {
        if viewModel.pinned.contains(fullName) {
            viewModel.pinned.removeAll { $0 == fullName }
        } else {
            viewModel.pinned.append(fullName)
        }
        applyQuery()
    }

    func showFileHistory(path: String, isDirectory: Bool) {
        viewModel.fileHistory = (path, !isDirectory)
        applyQuery()
    }

    var currentRefs: RefSnapshot? { history?.refs }

    /// A comparison reads older → newer: the commit further down the graph first.
    func compareOrder(_ selection: [ObjectID]) -> [ObjectID] {
        guard selection.count == 2, let a = snapshot.row(for: selection[0]), let b = snapshot.row(for: selection[1]),
            a < b
        else { return selection }
        return [selection[1], selection[0]]
    }

    // MARK: - Copy

    func copySelection(_ what: CopyKind) {
        let oids = selectedCommitRows().map { snapshot.row($0) }
        guard !oids.isEmpty else { return }
        let text: String
        switch what {
        case .sha: text = oids.map { $0.oid.hex(snapshot.format) }.joined(separator: "\n")
        case .shortSHA: text = oids.map { $0.oid.hex(snapshot.format, length: 7) }.joined(separator: "\n")
        case .subject: text = oids.map(\.subject).joined(separator: "\n")
        }
        Pasteboard.copy(text)
    }

    enum CopyKind { case sha, shortSHA, subject }

    func selectedCommitRows() -> [Int] {
        tableView.selectedRowIndexes.compactMap { row in
            if case .commit(let index) = displayRow(row) { return index }
            return nil
        }
    }

    // MARK: - Columns (resize, reorder)

    /// The user dragged a column edge. The message column has no width of its own, so dragging its edge
    /// resizes the column after it (or before it, when it is last) the other way.
    fileprivate func userResized(_ column: NSTableColumn, oldWidth: CGFloat?) {
        guard let kind = GraphColumnLayout.Column(rawValue: column.identifier.rawValue) else { return }
        if kind == .subject {
            guard let oldWidth else { return }
            let delta = column.width - oldWidth
            let visible = tableView.tableColumns.filter { !$0.isHidden }
            guard let index = visible.firstIndex(of: column) else { return }
            let candidates = Array(visible[(index + 1)...]) + Array(visible[..<index].reversed())
            guard
                let neighbor = candidates.first(where: { $0.identifier != Self.columnGraph }),
                let neighborKind = GraphColumnLayout.Column(rawValue: neighbor.identifier.rawValue)
            else { return }
            columns.widths[neighborKind] = max(neighborKind.minWidth, neighbor.width - delta)
        } else {
            columns.widths[kind] = column.width
        }
        refsHover.hide(animated: false)
        tab.ui[Self.columnsKey] = columns.json
        model.preferences.graphColumns = try? JSONEncoder().encode(columns.json)
        model.scheduleSave()
        updateGraphColumnWidth()
        fitSubjectColumn()
        invalidateCellDrawing()
    }

    private func invalidateCellDrawing() {
        tableView.needsLayout = true
        tableView.enumerateAvailableRowViews { row, _ in
            row.needsLayout = true
            for cell in row.subviews { cell.needsDisplay = true }
        }
        tableView.needsDisplay = true
        view.window?.invalidateCursorRects(for: tableView)
    }

    fileprivate func userMovedColumn() {
        let order = tableView.tableColumns.compactMap { GraphColumnLayout.Column(rawValue: $0.identifier.rawValue) }
        guard order != columns.order, order.count == columns.order.count else { return }
        columns.order = order
        columnsChanged()
    }

    // MARK: - Ref label hover

    /// Shows every label of the row under the pointer, in full, while it is over the branch column (or over
    /// the expanded labels themselves).
    private func updateRefsHover(row: Int?, point: NSPoint?) {
        let column = tableView.column(withIdentifier: Self.columnRefs)
        guard let row, let point, !isLiveScrolling, column >= 0, !tableView.tableColumns[column].isHidden,
            case .commit(let index) = displayRow(row), let display = cache.display(index)
        else {
            refsHover.hide()
            return
        }
        let labels = display.labels + (ghostLabel(forRow: row).map { [$0.label] } ?? [])
        guard !labels.isEmpty else { refsHover.hide(); return }
        let cellFrame = tableView.frameOfCell(atColumn: column, row: row)
        let showing = refsHover.row == row && !refsHover.isHidden
        guard
            cellFrame.contains(point) || (showing && refsHover.convert(refsHover.bounds, to: tableView).contains(point))
        else {
            refsHover.hide()
            return
        }
        guard !showing else { return }
        refsHover.show(
            row: row, labels: labels, slot: isFlat ? 0 : snapshot.row(index).nodeColor,
            isSelected: tableView.selectedRowIndexes.contains(row), style: style, cellFrame: cellFrame,
            maxWidth: tableView.visibleRect.maxX - cellFrame.minX, in: tableView)
    }

    // MARK: - State for the bar and overlays

    /// Observed by the overlay: loading skeleton, empty state, error banner.
    func updatePaneState() {
        guard let history else { return }
        let state: GraphViewModel.PaneState =
            history.snapshot.count > 0
            ? .ready : history.snapshot.complete ? .empty : history.error == nil ? .loading : .ready
        if viewModel.paneState != state { viewModel.paneState = state }
        if viewModel.historyError != history.error { viewModel.historyError = history.error }
    }

    var isLoadingFirstPage: Bool {
        (history?.snapshot.count ?? 0) == 0 && (history?.isLoading ?? true) && history?.error == nil
    }
    var isSlow: Bool { history?.isSlow ?? false }
    var historyError: GitCoreError? { history?.error }
    var isEmptyHistory: Bool { (history?.snapshot.complete ?? false) && (history?.snapshot.count ?? 0) == 0 }
    var loadedCount: Int { snapshot.count }

    func retry() { history?.retry() }
}

// MARK: - Data source & delegate

extension GraphViewController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        rowCount = computeRowCount()
        return rowCount
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view =
            tableView.makeView(withIdentifier: GraphTableView.rowIdentifier, owner: nil) as? GraphRowView
            ?? GraphRowView()
        view.identifier = GraphTableView.rowIdentifier
        view.resetHover()
        view.isSearchMatch = isMatch(row)
        view.startsAgeGroup = startsAgeGroup(row)
        // VoiceOver reads the row as one element (design §3.8); the lane drawing is decorative.
        switch displayRow(row) {
        case .commit(let index): view.setAccessibilityLabel(cache.display(index)?.accessibilityLabel)
        case .wip: view.setAccessibilityLabel("Uncommitted changes")
        case .footer: view.setAccessibilityLabel("Beginning of history, \(snapshot.count) commits")
        case nil: view.setAccessibilityLabel(nil)
        }
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let kind = displayRow(row) else { return nil }
        let id = tableColumn.identifier
        switch id {
        case Self.columnGraph:
            let cell = reuse(GraphCellView.self, id: id)
            switch kind {
            case .wip:
                cell.content = .wip(lane: Int(wipLane), color: snapshot.headRow.map { snapshot.row($0).nodeColor } ?? 0)
            case .commit(let index):
                let commit = snapshot.row(index)
                var decor = NodeDecor()
                decor.isRecoveryTip = viewModel.recoveryTip == commit.oid.hex(snapshot.format)
                decor.isStash = snapshot.stashes[commit.oid] != nil
                if let display = cache.display(index) {
                    decor.initials = display.initials
                    decor.email = display.authorEmail
                    if let stash = snapshot.stashes[commit.oid] {
                        decor.toolTip = "\(stash.name)\n\(DisplayText.sanitize(stash.subject))"
                    } else {
                        decor.toolTip = "\(display.authorName)\n\(display.authorEmail)\n\(display.date)"
                    }
                    decor.avatarSlot = display.avatarSlot
                    decor.hasRefs = !display.labels.isEmpty && refsConnectToGraph
                }
                if isFlat {
                    cell.content = .flat(isMerge: commit.isMerge, color: 0, decor)
                } else {
                    if showsWIP, let head = snapshot.headRow, index <= head {
                        let target = snapshot.row(head)
                        decor.wipConnection = EdgeSegment(
                            fromLane: wipLane, toLane: index == head ? target.nodeLane : wipLane,
                            color: target.nodeColor, half: index == head ? .top : .full)
                    }
                    cell.content = .commit(commit, decor)
                }
            case .footer:
                cell.content = .empty
            }
            return cell
        case Self.columnSubject:
            let cell = reuse(SubjectCellView.self, id: id)
            var content = SubjectCellView.Content()
            cell.toolTip = nil
            switch kind {
            case .wip:
                content.subject = "// WIP"
                content.style = .wip(changedFiles: session.status?.summary?.changedFiles ?? 0)
                if let summary = session.status?.summary {
                    var parts: [String] = []
                    if summary.staged > 0 { parts.append("\(summary.staged) staged") }
                    if summary.unstaged > 0 { parts.append("\(summary.unstaged) unstaged") }
                    if summary.untracked > 0 { parts.append("\(summary.untracked) untracked") }
                    if summary.conflicted > 0 { parts.append("\(summary.conflicted) conflicted") }
                    cell.toolTip = parts.joined(separator: " · ")
                }
            case .commit(let index):
                if let display = cache.display(index) { content.subject = display.subject }
                content.timeTag = timeTag(forRow: row)
                if let stash = snapshot.stashes[snapshot.row(index).oid] {
                    cell.toolTip = "\(stash.name) · \(DisplayText.sanitize(stash.subject))"
                }
            case .footer:
                content.style = .footer
                let count = snapshot.count.formatted()
                content.subject =
                    snapshot.isShallow
                    ? "Shallow history — earlier commits not fetched · \(count) commits"
                    : "Beginning of history · \(count) commits"
            }
            cell.content = content
            return cell
        case Self.columnRefs:
            let cell = reuse(RefsCellView.self, id: id)
            var content = RefsCellView.Content()
            if case .commit(let index) = kind, let display = cache.display(index) {
                content.labels = display.labels
                content.labelColor = isFlat ? 0 : snapshot.row(index).nodeColor
            }
            content.connects = refsConnectToGraph
            if let ghost = ghostLabel(forRow: row) {
                content.ghost = ghost.label
                content.ghostStrength = ghost.strength
            }
            cell.content = content
            return cell
        case Self.columnAuthor:
            let cell = reuse(AuthorCellView.self, id: id)
            if case .commit(let index) = kind, let display = cache.display(index) {
                cell.name = display.authorName
                cell.toolTip = display.authorName.isEmpty ? nil : "\(display.authorName) <\(display.authorEmail)>"
            } else {
                cell.name = ""
                cell.toolTip = nil
            }
            cell.needsDisplay = true
            return cell
        case Self.columnDate, Self.columnSHA:
            let cell = reuse(TextCellView.self, id: id)
            cell.monospaced = id == Self.columnSHA
            if case .commit(let index) = kind, let display = cache.display(index) {
                cell.text = id == Self.columnSHA ? display.shortSHA : display.date
                cell.toolTip = id == Self.columnDate ? display.dateTooltip : nil
            } else {
                cell.text = ""
                cell.toolTip = nil
            }
            return cell
        default:
            return nil
        }
    }

    private func reuse<V: NSView>(_ type: V.Type, id: NSUserInterfaceItemIdentifier) -> V {
        if let view = tableView.makeView(withIdentifier: id, owner: nil) as? V {
            assignStyle(view)
            return view
        }
        let view = V(frame: .zero)
        view.identifier = id
        assignStyle(view)
        return view
    }

    private func assignStyle(_ view: NSView) {
        switch view {
        case let cell as GraphCellView: cell.style = style
        case let cell as SubjectCellView: cell.style = style
        case let cell as RefsCellView: cell.style = style
        case let cell as AuthorCellView: cell.style = style
        case let cell as TextCellView: cell.style = style
        default: break
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        displayRow(row) != .footer
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        refsHover.hide(animated: false)
        refreshGhosts()
        guard !isSyncingSelection else { return }
        var rows = tableView.selectedRowIndexes
        // Compare takes exactly two commits; a third replaces the oldest selection.
        var commits: [ObjectID] = []
        var wip = false
        for row in rows {
            switch displayRow(row) {
            case .wip: wip = true
            case .commit(let index): commits.append(snapshot.row(index).oid)
            default: break
            }
        }
        let previous = viewModel.selection
        var ordered = previous.filter { commits.contains($0) }
        for oid in commits where !ordered.contains(oid) { ordered.append(oid) }
        if ordered.count + (wip ? 1 : 0) > 2 {
            ordered = Array(ordered.suffix(wip ? 1 : 2))
            rows = IndexSet(ordered.compactMap { oid in snapshot.row(for: oid).flatMap { tableRow(forCommit: $0) } })
            if wip { rows.insert(0) }
            isSyncingSelection = true
            tableView.selectRowIndexes(rows, byExtendingSelection: false)
            isSyncingSelection = false
        }
        viewModel.selection = ordered
        viewModel.wipSelected = wip
        if let tip = viewModel.recoveryTip, !ordered.contains(where: { $0.hex(snapshot.format) == tip }) {
            clearRecoveryTip()
        }
        actions.selectionChanged(viewModel)
    }

    func tableViewColumnDidResize(_ notification: Notification) {
        // The table also resizes its columns by itself: it rounds them to device pixels when the zoom changes.
        guard let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn,
            !isFittingColumns, tableView.isUserResizingColumn
        else { return }
        userResized(
            column, oldWidth: (notification.userInfo?["NSOldWidth"] as? NSNumber).map { CGFloat($0.doubleValue) })
    }

    func tableViewColumnDidMove(_ notification: Notification) {
        userMovedColumn()
    }
}

// MARK: - Context menus (design §3.6)

extension GraphViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === columnsMenu {
            buildColumnsMenu()
            return
        }
        menu.removeAllItems()
        menu.minimumWidth = 360
        guard !session.isBusy else { return }
        let row = tableView.clickedRow
        guard row >= 0, let kind = displayRow(row) else { return }
        guard case .commit(let index) = kind else { return }  // WIP row: no copy actions
        let previousSelection = viewModel.selection
        let pill = pillUnderClick(row: row)
        if !tableView.selectedRowIndexes.contains(row) {
            tableView.selectRowIndexes([row], byExtendingSelection: false)
        }
        let commit = snapshot.row(index)
        func item(_ title: String, _ action: @escaping () -> Void) {
            menu.addItem(ClosureMenuItem(title: title, action: action))
        }
        if let stash = snapshot.stashes[commit.oid], let operations {
            item("Apply \(stash.name)") { operations.apply(stash, pop: false) }
            item("Pop \(stash.name)") { operations.apply(stash, pop: true) }
            menu.addItem(.separator())
            item("Copy SHA") { Pasteboard.copy(stash.oid) }
            item("Drop \(stash.name)…") { operations.drop(stash) }
            return
        }
        // A ref label under the cursor adds label actions first.
        selectedRefName = pill?.label?.fullName
        if let label = pill?.label, let fullName = label.fullName {
            labelItems(label, fullName: fullName).forEach(menu.addItem)
            return
        } else if pill?.isOverflow == true {
            // `+N`: every ref on this commit, each with its own actions.
            for label in cache.labels(for: commit.oid) {
                guard let fullName = label.fullName else { continue }
                let parent = NSMenuItem(title: label.text, action: nil, keyEquivalent: "")
                let submenu = NSMenu(title: label.text)
                labelItems(label, fullName: fullName).forEach(submenu.addItem)
                parent.submenu = submenu
                menu.addItem(parent)
            }
            menu.addItem(.separator())
        }
        item("Copy SHA") { [weak self] in self?.copySelection(.sha) }
        item("Copy Short SHA") { [weak self] in self?.copySelection(.shortSHA) }
        item("Copy Subject") { [weak self] in self?.copySelection(.subject) }
        menu.addItem(.separator())
        if session.info?.topLevel != nil {
            item("Compare with Working Directory") { [weak self] in
                guard let self else { return }
                self.viewModel.selection = [commit.oid]
                self.viewModel.wipSelected = true
                if self.showsWIP {
                    self.isSyncingSelection = true
                    self.tableView.selectRowIndexes([0, row], byExtendingSelection: false)
                    self.isSyncingSelection = false
                }
                self.actions.selectionChanged(self.viewModel)
            }
        }
        if let other = previousSelection.last(where: { $0 != commit.oid }) {
            item("Compare with Selected") { [weak self] in
                guard let self else { return }
                self.viewModel.selection = [other, commit.oid]
                self.restoreSelection()
                self.actions.selectionChanged(self.viewModel)
            }
        }
        if let branch = cache.labels(for: commit.oid).first(where: { $0.fullName != nil && $0.kind != .tag }),
            let fullName = branch.fullName, labelUnderClick(row: row) == nil
        {
            item("Solo \(branch.text)") { [weak self] in self?.solo(fullName) }
        }
        if let operations, session.info?.topLevel != nil {
            commitWriteItems(commit.oid.hex(snapshot.format), parentCount: commit.parentCount, operations: operations)
                .forEach(menu.addItem)
        }
    }

    /// Phase 4 write actions on a commit (design §3.6–§3.7, §3.10).
    private func commitWriteItems(_ hex: String, parentCount: Int, operations: OperationsController) -> [NSMenuItem] {
        let short = String(hex.prefix(7))
        let current = operations.currentBranch ?? "HEAD"
        let isHead = session.status?.branch.oid == hex
        let selected = selectedCommitRows().map { snapshot.row($0).oid.hex(snapshot.format) }
        var items: [NSMenuItem] = [.separator()]
        items.append(ClosureMenuItem(title: "Check Out \(short)…") { operations.switchTo(.detach(hex)) })
        items.append(ClosureMenuItem(title: "New Branch Here…") { operations.newBranch(at: hex, label: short) })
        items.append(ClosureMenuItem(title: "Create Tag Here…") { operations.newTag(at: hex, label: short) })
        items.append(
            ClosureMenuItem(title: "Create Annotated Tag Here…") {
                operations.newTag(at: hex, label: short, annotated: true)
            })
        items.append(ClosureMenuItem(title: "Create Patch from Commit…") { operations.exportPatch(hex) })
        items.append(ClosureMenuItem(title: "Create Worktree from Commit…") { operations.createWorktree(at: hex) })
        items.append(operations.resetMenu(at: hex))
        items.append(.separator())
        items.append(
            contentsOf: operations.commitSurgeryMenuItems(
                for: hex, parentCount: parentCount,
                singleSelection: selected.count == 1))
        if !operations.headIsDetached, session.operationState == .clean, !session.isBusy {
            items.append(
                ClosureMenuItem(title: "Interactive Rebase from Here…") { operations.beginInteractiveRebase(from: hex) }
            )
        }
        items.append(.separator())
        if !isHead {
            items.append(
                ClosureMenuItem(title: "Merge \(short) into \(current)…") {
                    operations.merge(source: hex, label: short)
                })
            items.append(
                ClosureMenuItem(title: "Rebase \(current) onto \(short)…") {
                    operations.rebase(onto: hex, label: short)
                })
            let picks = selected.contains(hex) ? selected : [hex]
            items.append(
                ClosureMenuItem(title: picks.count == 1 ? "Cherry-pick \(short)" : "Cherry-pick \(picks.count) Commits")
                {
                    operations.cherryPick(picks)
                })
        }
        items.append(ClosureMenuItem(title: "Revert \(short)") { operations.revert(hex) })
        if let remote = operations.webRemoteURL, let url = WebLink.map(remoteURL: remote, target: .commit(hex)) {
            items.append(.separator())
            items.append(
                ClosureMenuItem(title: "Copy Link to Commit on \(url.host == "gitlab.com" ? "GitLab" : "GitHub")") {
                    Pasteboard.copy(url.absoluteString)
                })
        }
        return items
    }

    private func labelUnderClick(row: Int) -> RefLabel? { pillUnderClick(row: row)?.label }

    /// The pill under the click in the ref column; `isOverflow` for the `+N` pill.
    private func pillUnderClick(row: Int) -> (label: RefLabel?, isOverflow: Bool)? {
        guard let event = NSApp.currentEvent else { return nil }
        if refsHover.row == row, !refsHover.isHidden {
            // The expanded labels cover the cell: the click is on what is shown.
            let point = refsHover.convert(event.locationInWindow, from: nil)
            return refsHover.label(at: point).map { ($0, false) }
        }
        guard
            let column = tableView.tableColumns.firstIndex(where: { $0.identifier == Self.columnRefs }),
            let cell = tableView.view(atColumn: column, row: row, makeIfNecessary: false) as? RefsCellView
        else { return nil }
        let point = cell.convert(event.locationInWindow, from: nil)
        return cell.label(at: point)
    }

    /// Copy / pin / solo / navigator actions for one ref label.
    private func labelItems(_ label: RefLabel, fullName: String) -> [NSMenuItem] {
        let pinned = viewModel.pinned.contains(fullName)
        var write: [NSMenuItem] = []
        if let operations, let ref = operations.refs?.ref(named: fullName) {
            write = NavigatorViewController.branchWriteItems(ref, operations: operations) + [.separator()]
        }
        return write + [
            ClosureMenuItem(title: fullName.hasPrefix("refs/tags/") ? "Copy Tag Name" : "Copy Branch Name") {
                Pasteboard.copy(label.text)
            },
            ClosureMenuItem(title: pinned ? "Unpin" : "Pin to Left") { [weak self] in self?.togglePin(fullName) },
            ClosureMenuItem(title: "Solo \(label.text)") { [weak self] in self?.solo(fullName) },
            ClosureMenuItem(title: "Show in Navigator") { [weak self] in self?.actions.showInNavigator(fullName) },
        ]
    }
}

/// A menu item that runs a closure (context menus built per click).
final class ClosureMenuItem: NSMenuItem, NSMenuItemValidation {
    private let handler: () -> Void

    init(title: String, action handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func run() { handler() }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { isEnabled }
}

enum Pasteboard {
    @MainActor static func copy(_ text: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
    }
}

/// The graph pane's root view: opaque canvas.
final class GraphRootView: NSView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        ColorToken.surfaceCanvas.nsColor.setFill()
        dirtyRect.fill()
    }
}

/// Keyboard, copy and hover for the graph table.
final class GraphTableView: NSTableView, @MainActor NSAccessibilityCustomRotorItemSearchDelegate {
    static let rowIdentifier = NSUserInterfaceItemIdentifier("graphRow")
    weak var controller: GraphViewController?

    /// VoiceOver rotors: Branches and Tags, Merge Commits, HEAD (the lane drawing is decorative; topology is
    /// in each row's label).
    override func accessibilityCustomRotors() -> [NSAccessibilityCustomRotor] {
        GraphViewController.GraphRotor.allCases.map {
            NSAccessibilityCustomRotor(label: $0.rawValue, itemSearchDelegate: self)
        }
    }

    func rotor(
        _ rotor: NSAccessibilityCustomRotor, resultFor searchParameters: NSAccessibilityCustomRotor.SearchParameters
    ) -> NSAccessibilityCustomRotor.ItemResult? {
        guard let kind = GraphViewController.GraphRotor(rawValue: rotor.label) else { return nil }
        let currentView = searchParameters.currentItem?.targetElement as? NSView
        let current = currentView.map { self.row(for: $0) }.flatMap { $0 >= 0 ? $0 : nil }
        let forward = searchParameters.searchDirection == .next
        guard let row = controller?.rotorRow(kind, from: current, forward: forward) else { return nil }
        scrollRowToVisible(row)
        guard let view = rowView(atRow: row, makeIfNecessary: true) else { return nil }
        return NSAccessibilityCustomRotor.ItemResult(targetElement: view)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        controller?.applyRowHeight()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        controller?.applyRowHeight()
    }

    private var tracking: NSTrackingArea?
    private var resizingColumn: NSTableColumn?
    private var resizeStart: (x: CGFloat, width: CGFloat)?

    /// The user is dragging a column's edge, between the rows or in the header.
    var isUserResizingColumn: Bool { resizingColumn != nil }

    /// Starts dragging the column edge under the mouse, if there is one.
    func beginResizing(with event: NSEvent, columns: [NSTableColumn]? = nil) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        guard let column = boundary(at: point, of: columns) else { return false }
        resizingColumn = column
        resizeStart = (point.x, column.width)
        return true
    }

    func continueResizing(with event: NSEvent) -> Bool {
        guard let column = resizingColumn, let start = resizeStart else { return false }
        let point = convert(event.locationInWindow, from: nil)
        column.width = max(column.minWidth, start.width + point.x - start.x)
        return true
    }

    func endResizing() -> Bool {
        guard resizingColumn != nil else { return false }
        resizingColumn = nil
        resizeStart = nil
        window?.invalidateCursorRects(for: self)
        return true
    }

    /// The column whose trailing edge is at `point`. The last one's edge is the list's own, unless asked for.
    func boundary(at point: NSPoint, of columns: [NSTableColumn]? = nil) -> NSTableColumn? {
        (columns ?? tableColumns.filter { !$0.isHidden }.dropLast()).first { column in
            let index = self.column(withIdentifier: column.identifier)
            return abs(rect(ofColumn: index).maxX - point.x) <= 4
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(visibleRect, cursor: .pointingHand)
        for column in tableColumns.filter({ !$0.isHidden }).dropLast() {
            let x = rect(ofColumn: self.column(withIdentifier: column.identifier)).maxX
            addCursorRect(
                NSRect(x: x - 4, y: visibleRect.minY, width: 8, height: visibleRect.height), cursor: .resizeLeftRight)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard controller?.session.isBusy != true, !beginResizing(with: event) else { return }
        controller?.clickedRef(
            row: row(at: convert(event.locationInWindow, from: nil)), doubleClick: event.clickCount == 2)
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if !continueResizing(with: event) { super.mouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        if !endResizing() { super.mouseUp(with: event) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        controller?.mouseMoved(toRow: row >= 0 ? row : nil, at: point)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        controller?.mouseMoved(toRow: nil)
    }

    @objc func copy(_ sender: Any?) {
        controller?.copySelection(.sha)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return !(controller?.selectedCommitRows().isEmpty ?? true) }
        return super.validateUserInterfaceItem(item)
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 53:  // Esc
            if controller?.actions.interceptEscape() == true { return }
            controller?.clearModes()
        case 126 where modifiers.contains(.command):  // ⌘↑
            guard numberOfRows > 0 else { return }
            selectRowIndexes([0], byExtendingSelection: false)
            scrollRowToVisible(0)
        case 125 where modifiers.contains(.command):  // ⌘↓
            guard numberOfRows > 0 else { return }
            selectRowIndexes([numberOfRows - 1], byExtendingSelection: false)
            scrollRowToVisible(numberOfRows - 1)
        default:
            super.keyDown(with: event)
        }
    }
}

extension GraphViewController: NSMenuItemValidation {}

extension GraphTableView: WorkspaceZoomAware {
    func canvasZoomDidChange() { controller?.applyRowHeight() }
}
