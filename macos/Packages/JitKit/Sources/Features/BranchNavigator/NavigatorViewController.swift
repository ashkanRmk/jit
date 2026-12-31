import AppKit
import DesignSystem
import GitCore
import Services
import SwiftUI

/// Left sidebar (design §3.5): Local / Remote / Tags in a view-based `NSOutlineView` (row reuse, so 10k
/// branches stay responsive) on the system's glass sidebar material. Double-click checks out; the context
/// menus carry the Phase 4 branch operations.
@MainActor
final class NavigatorViewController: NSViewController {
    struct Actions {
        var showInGraph: (ObjectID) -> Void = { _ in }
        var solo: (String) -> Void = { _ in }
        var togglePin: (String) -> Void = { _ in }
        var isPinned: (String) -> Bool = { _ in false }
    }

    let tab: TabModel
    let model: AppModel
    var actions = Actions()
    var repository: RepositoryHandle?
    /// Phase 4 write actions (checkout, branch operations, stashes).
    var operations: OperationsController?
    /// The tab's graph: the branch header at the top shows and switches its current branch.
    weak var graph: GraphViewController?
    /// The profile row at the bottom (the profile switcher popover opens from it).
    private(set) weak var profileAnchor: NSView?

    private var tagPopover: NSPopover?
    private var tagDetailsModel: TagDetailsModel?
    private let outline = NavigatorOutlineView()
    private let filter = SidebarFilter()
    private var roots: [NavigatorNode] = []
    private var refs: RefSnapshot?
    private var stashes: [StashEntry]?
    private var worktrees: [WorktreeInfo]?
    private var worktreeError = false
    private var expanded = Set<String>()
    private var savedExpansion: Set<String>?
    private var isRestoringExpansion = false

    static let expandedKey = "navigator.expanded"
    /// Stored with the expansion set once a tab has seen the Stashes section (collapsing it then sticks).
    static let stashesSeenMarker = "marker/stashes"

    init(tab: TabModel, model: AppModel) {
        self.tab = tab
        self.model = model
        super.init(nibName: nil, bundle: nil)
        if case .array(let values) = tab.ui[Self.expandedKey] {
            expanded = Set(values.compactMap { if case .string(let s) = $0 { s } else { nil } })
            // Tabs saved before Phase 4 have no Stashes section yet: start it expanded.
            if !values.contains(.string(Self.stashesSeenMarker)) {
                expanded.formUnion(["section/Stashes", Self.stashesSeenMarker])
            }
            if !expanded.contains("marker/worktrees") {
                expanded.formUnion(["section/Worktrees", "marker/worktrees"])
            }
        } else {
            expanded = [
                "section/Local", "section/Remote", "section/Stashes", Self.stashesSeenMarker, "section/Worktrees",
                "marker/worktrees",
            ]
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        let root = NSView()
        filter.onChange = { [weak self] in self?.filterChanged() }
        let filterHost = WorkspaceHostingView(rootView: SidebarFilterField(filter: filter))
        filterHost.translatesAutoresizingMaskIntoConstraints = false
        filterHost.providesIntrinsicWidth = false

        outline.style = .sourceList
        outline.headerView = nil
        outline.rowSizeStyle = .custom
        outline.rowHeight = SidebarMetrics.rowHeight
        outline.floatsGroupRows = false
        outline.indentationPerLevel = Space.s6
        outline.autoresizesOutlineColumn = false
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ref"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.dataSource = self
        outline.delegate = self
        outline.controller = self
        outline.target = self
        outline.action = #selector(rowClicked)
        outline.doubleAction = #selector(rowDoubleClicked)
        outline.menu = NSMenu()
        outline.menu?.delegate = self
        outline.setAccessibilityLabel("Branches, tags and worktrees")

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(filterHost)
        root.addSubview(scroll)
        let footer = WorkspaceHostingView(rootView: SidebarFooter(store: model.profiles))
        footer.translatesAutoresizingMaskIntoConstraints = false
        footer.sizingOptions = []
        footer.safeAreaRegions = []
        root.addSubview(footer)
        profileAnchor = footer
        var filterTop = filterHost.topAnchor.constraint(
            equalTo: root.safeAreaLayoutGuide.topAnchor, constant: Space.s4 + PixelGrid.tieBreak)
        if let graph {
            let header = WorkspaceHostingView(rootView: SidebarBranchHeader(source: .init(graph)))
            header.translatesAutoresizingMaskIntoConstraints = false
            header.sizingOptions = [.intrinsicContentSize]
            header.providesIntrinsicWidth = false
            header.safeAreaRegions = []
            root.addSubview(header)
            NSLayoutConstraint.activate([
                header.topAnchor.constraint(
                    equalTo: root.safeAreaLayoutGuide.topAnchor, constant: Space.s3 + PixelGrid.tieBreak),
                header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ])
            filterTop = filterHost.topAnchor.constraint(equalTo: header.bottomAnchor, constant: Space.s4)
        }
        NSLayoutConstraint.activate([
            filterTop,
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: SidebarMetrics.footerHeight),
            filterHost.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Space.s5),
            filterHost.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Space.s5),
            scroll.topAnchor.constraint(equalTo: filterHost.bottomAnchor, constant: Space.s4),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor),
        ])
        view = root
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        fitColumn()
    }

    /// Gives the column exactly the room there is. The outline's own resizing leaves it up to half a point off after a
    /// zoom, and other than after zooming the other way.
    private func fitColumn() {
        guard let column = outline.tableColumns.first, let clip = outline.enclosingScrollView?.contentView else {
            return
        }
        // A source list has room beside its column, the same on both sides, and between two of them. Both are whole
        // points, before the outline moves them to a pixel of the zoom level.
        let rect = outline.rect(ofColumn: 0)
        let width =
            clip.bounds.width - (2 * rect.minX).rounded() - (rect.width - column.width).rounded()
        if width > 0, abs(column.width - width) > 0.01 { column.width = width }
    }

    /// The tab closed: drop the hosted SwiftUI rows (P6.6).
    func tearDown() {
        tagDetailsModel?.cancel(); tagDetailsModel = nil
        tagPopover?.performClose(nil); tagPopover = nil
        for subview in view.subviews where subview is WorkspaceHostingView<SidebarBranchHeader> {
            subview.removeFromSuperview()
        }
    }

    /// New stash list from the session (P4.16).
    func update(stashes: [StashEntry]?) {
        guard stashes != self.stashes else { return }
        self.stashes = stashes
        rebuild()
    }

    func update(worktrees: [WorktreeInfo]?, failed: Bool) {
        guard worktrees != self.worktrees || failed != worktreeError else { return }
        self.worktrees = worktrees
        worktreeError = failed
        rebuild()
    }

    /// New refs from the history controller.
    func update(refs: RefSnapshot) {
        guard refs.revision != self.refs?.revision else { return }
        self.refs = refs
        rebuild()
    }

    private func filterChanged() {
        let filter = filter.text
        if !filter.isEmpty, savedExpansion == nil { savedExpansion = expanded }
        rebuild()
        if filter.isEmpty, let saved = savedExpansion {
            savedExpansion = nil
            expanded = saved
            applyExpansion()
        }
    }

    func focusFilter() {
        filter.focus()
    }

    private func rebuild() {
        guard let refs else { return }
        let filter = filter.text
        roots = NavigatorTreeBuilder.build(
            refs, filter: filter, stashes: stashes, worktrees: worktrees, currentPath: tab.path,
            worktreeError: worktreeError)
        outline.reloadData()
        if !filter.isEmpty {
            // Auto-expand everything leading to a match while filtering.
            var ids = Set<String>()
            for root in roots { ids.formUnion(root.expandableIDs { FuzzyMatch.matches(filter, $0.shortName) }) }
            isRestoringExpansion = true
            for node in allNodes()
            where ids.contains(node.id) || node.kind == .section(.local) || node.kind == .section(.worktrees) {
                outline.expandItem(node)
            }
            isRestoringExpansion = false
        } else {
            applyExpansion()
        }
    }

    private func applyExpansion() {
        isRestoringExpansion = true
        for node in allNodes() where expanded.contains(node.id) { outline.expandItem(node) }
        isRestoringExpansion = false
    }

    private func allNodes() -> [NavigatorNode] {
        var result: [NavigatorNode] = []
        func walk(_ nodes: [NavigatorNode]) {
            for node in nodes {
                result.append(node)
                walk(node.children)
            }
        }
        walk(roots)
        return result
    }

    private func persistExpansion() {
        guard !isRestoringExpansion, filter.text.isEmpty else { return }
        tab.ui[Self.expandedKey] = .array(expanded.sorted().map(JSONValue.string))
        model.scheduleSave()
    }

    /// Reveals and selects a ref's row (graph label ▸ Show in Navigator).
    func reveal(fullName: String) {
        filter.text = ""
        guard let node = allNodes().first(where: { $0.ref?.fullName == fullName }) else { return }
        var ancestors: [NavigatorNode] = []
        var current = outline.parent(forItem: node) as? NavigatorNode
        while let parent = current {
            ancestors.insert(parent, at: 0)
            current = outline.parent(forItem: parent) as? NavigatorNode
        }
        if ancestors.isEmpty {
            // Not yet loaded as a child row: expand every folder on its id path.
            for candidate in allNodes() where candidate.children.contains(where: { $0 === node }) {
                ancestors.append(candidate)
            }
        }
        for ancestor in ancestors { outline.expandItem(ancestor) }
        let row = outline.row(forItem: node)
        guard row >= 0 else { return }
        outline.selectRowIndexes([row], byExtendingSelection: false)
        outline.scrollRowToVisible(row)
        view.window?.makeFirstResponder(outline)
    }

    /// Double-click checks out: a local branch is switched to; a remote branch checks out its local tracking
    /// branch (created when missing); a stash is applied only from its menu.
    @objc func rowDoubleClicked() {
        let row = outline.clickedRow
        guard row >= 0, let node = outline.item(atRow: row) as? NavigatorNode else { return }
        if let worktree = node.worktree {
            operations?.openWorktree(worktree)
            return
        }
        if let ref = node.ref, ref.kind == .local || ref.kind == .remote, let operations {
            if ref.isHead { return showInGraph(row: row) }
            operations.checkout(ref: ref)
        } else {
            showInGraph(row: row)
        }
    }

    @objc func rowClicked() {
        let row = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        showInGraph(row: row)
    }

    func showInGraph(row: Int) {
        guard row >= 0, let node = outline.item(atRow: row) as? NavigatorNode else { return }
        if let stash = node.stash, let oid = ObjectID(hex: stash.oid) {
            if graph?.revealStash(oid) != true { operations?.inspectCommit(oid) }
            return
        }
        guard let commit = node.ref?.commit else { return }
        actions.showInGraph(commit)
    }

    private func showTagDetails(_ ref: GitRef, row: Int) {
        // Let the context menu finish tracking before presenting another transient surface.
        DispatchQueue.main.async { [weak self] in
            self?.presentTagDetails(ref, row: row)
        }
    }

    private func presentTagDetails(_ ref: GitRef, row: Int) {
        guard let operations, view.window != nil,
            let current = (outline.item(atRow: row) as? NavigatorNode)?.ref,
            current.fullName == ref.fullName, current.object == ref.object,
            let rowView = outline.rowView(atRow: row, makeIfNecessary: false)
        else { return }
        tagPopover?.performClose(nil)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        let details = TagDetailsModel()
        tagDetailsModel = details
        popover.contentViewController = NSHostingController(
            rootView: TagManagementView(
                controller: operations, ref: ref,
                dismiss: { [weak popover] in popover?.performClose(nil) }, model: details))
        tagPopover = popover
        popover.show(relativeTo: rowView.bounds, of: rowView, preferredEdge: .maxX)
    }

}

extension NavigatorViewController: NSOutlineViewDataSource, NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? NavigatorNode)?.children.count ?? roots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? NavigatorNode)?.children[index] ?? roots[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? NavigatorNode)?.isExpandable ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        if case .section = (item as? NavigatorNode)?.kind { return true }
        return false
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard let node = item as? NavigatorNode else { return false }
        if case .section = node.kind { return false }
        if case .note = node.kind { return false }
        return true
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? NavigatorNode else { return nil }
        if case .worktree(let worktree, let current) = node.kind {
            let id = NSUserInterfaceItemIdentifier("worktreeCell")
            let cell =
                outlineView.makeView(withIdentifier: id, owner: nil) as? WorktreeNavigatorCell
                ?? WorktreeNavigatorCell()
            cell.identifier = id
            cell.configure(worktree, current: current)
            return cell
        }
        let id = NSUserInterfaceItemIdentifier("navigatorCell")
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? NavigatorCellView ?? NavigatorCellView()
        cell.identifier = id
        cell.configure(
            node, pinned: node.ref.map { actions.isPinned($0.fullName) } ?? false,
            canCreateTag: refs?.head.commit != nil, createTag: { [weak self] in self?.operations?.newTagAtHead() },
            canDelete: node.ref.map { $0.kind == .local && !$0.isHead && refs?.hasRemoteCounterpart($0) == false }
                ?? false,
            deleteBranch: { [weak self] in
                if let ref = node.ref { self?.operations?.delete(branch: ref.shortName) }
            },
            cleanUpBranches: { [weak self] in self?.operations?.cleanUpLocalBranches() },
            createWorktree: { [weak self] in self?.operations?.newWorktree() },
            refreshRemote: { [weak self] in
                if case .remote(let name) = node.kind { self?.operations?.fetch(remote: name, prune: true) }
            })
        return cell
    }

    /// Rows on whole device pixels: the source list's own spacing between sections is in points.
    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let id = NSUserInterfaceItemIdentifier("navigatorRow")
        let row =
            outlineView.makeView(withIdentifier: id, owner: nil) as? PixelAlignedTableRowView
            ?? PixelAlignedTableRowView()
        row.identifier = id
        if case .section = (item as? NavigatorNode)?.kind {
            row.spanningCellInsets = SidebarMetrics.sectionInsets
        } else {
            row.spanningCellInsets = nil
        }
        return row
    }

    /// Section rows are taller: the extra height is the gap between two section containers.
    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        // `rowHeight` follows the system's sidebar icon size.
        var height = outlineView.rowHeight
        if case .section = (item as? NavigatorNode)?.kind {
            height += NavigatorOutlineView.sectionGap
        } else if (item as? NavigatorNode)?.worktree != nil {
            height += TypeToken.caption.lineHeight + Space.s2
        }
        // Each row starts where the one above ends, so a row (with its spacing) takes a whole number of
        // device pixels at every workspace zoom. Rows that end between pixels blur their text, and Auto
        // Layout's pixel rounding inside their cells may never settle (a layout loop AppKit aborts on).
        let spacing = outlineView.intercellSpacing.height
        return outlineView.pixelAligned(height + spacing) - spacing
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? NavigatorNode else { return }
        if !isRestoringExpansion, filter.text.isEmpty {
            expanded.insert(node.id)
            persistExpansion()
        }
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? NavigatorNode else { return }
        if !isRestoringExpansion, filter.text.isEmpty {
            expanded.remove(node.id)
            persistExpansion()
        }
    }
}

extension NavigatorViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.minimumWidth = 360
        let row = outline.clickedRow
        func item(_ title: String, _ action: @escaping () -> Void) {
            menu.addItem(ClosureMenuItem(title: title, action: action))
        }
        if row >= 0, let node = outline.item(atRow: row) as? NavigatorNode, let operations,
            node.kind == .section(.worktrees) || node.id.hasPrefix("note/worktrees") || node.worktree != nil
        {
            if let worktree = node.worktree {
                item("Open Worktree") { operations.openWorktree(worktree) }
                item("Reveal in Finder") { RepositoryActions.revealInFinder(worktree.path) }
                item("Open in Terminal") { RepositoryActions.openInTerminal(worktree.path) }
                item("Copy Path") { Pasteboard.copy(worktree.path) }
                menu.addItem(.separator())
                if !worktree.isMain {
                    item(worktree.locked == nil ? "Lock Worktree" : "Unlock Worktree") {
                        operations.lockWorktree(worktree)
                    }
                    if worktree.locked == nil {
                        let isOpen = operations.worktreeIsOpen(worktree)
                        let move = ClosureMenuItem(title: "Move Worktree…") { operations.moveWorktree(worktree) }
                        let remove = ClosureMenuItem(title: "Remove Worktree…") { operations.removeWorktree(worktree) }
                        move.isEnabled = !isOpen
                        remove.isEnabled = !isOpen
                        if isOpen { move.toolTip = "Close this worktree’s tab first."; remove.toolTip = move.toolTip }
                        menu.addItem(move); menu.addItem(remove)
                    }
                    menu.addItem(.separator())
                }
            }
            item("Create Worktree…") { operations.newWorktree() }
            item("Refresh Worktrees") { operations.session.loadWorktrees() }
            item("Prune Missing Worktrees…") { operations.pruneWorktrees() }
            return
        }
        if row >= 0, let node = outline.item(atRow: row) as? NavigatorNode, let stash = node.stash, let operations {
            item("Apply \(stash.name)") { operations.apply(stash, pop: false) }
            item("Pop \(stash.name)") { operations.apply(stash, pop: true) }
            item("Show Changes") { [weak self] in self?.showInGraph(row: row) }
            menu.addItem(.separator())
            item("Copy SHA") { Pasteboard.copy(stash.oid) }
            menu.addItem(.separator())
            item("Drop \(stash.name)…") { operations.drop(stash) }
            return
        }
        if row >= 0, let node = outline.item(atRow: row) as? NavigatorNode, node.kind == .section(.stashes),
            let operations
        {
            item("Stash Changes…") { operations.createStash() }
            return
        }
        if row >= 0, let node = outline.item(atRow: row) as? NavigatorNode,
            node.kind == .section(.tags) || node.id == "note/notags", let operations
        {
            if refs?.head.commit != nil { item("Create Tag at HEAD…") { operations.newTagAtHead() } }
            return
        }
        if row >= 0, let node = outline.item(atRow: row) as? NavigatorNode, let operations {
            if node.kind == .section(.local) || node.kind == .section(.remote) {
                item("Clean Up Local Branches…") { operations.cleanUpLocalBranches() }
                item("Fetch All and Prune") { operations.fetchAll() }
                return
            }
            if case .remote(let name) = node.kind {
                item("Fetch \(name) and Prune") { operations.fetch(remote: name, prune: true) }
                item("Clean Up Local Branches…") { operations.cleanUpLocalBranches() }
                return
            }
        }
        guard row >= 0, let node = outline.item(atRow: row) as? NavigatorNode, let ref = node.ref else { return }
        let format = refs?.format ?? .sha1
        switch ref.kind {
        case .tag:
            if let operations, let commit = ref.commit {
                let hex = commit.hex(format)
                item("Check Out \(ref.shortName)…") { operations.switchTo(.detach(hex)) }
                item("New Branch Here…") { operations.newBranch(at: ref.fullName, label: ref.shortName) }
                item("Merge \(ref.shortName) into \(operations.currentBranch ?? "HEAD")…") {
                    operations.merge(source: ref.fullName, label: ref.shortName)
                }
                menu.addItem(.separator())
            }
            item("Copy Tag Name") { Pasteboard.copy(ref.shortName) }
            item("Copy SHA") { Pasteboard.copy((ref.commit ?? ref.object).hex(format)) }
            if ref.commit != nil { item("Show in Graph") { [weak self] in self?.showInGraph(row: row) } }
            item("Tag Details and Actions…") { [weak self] in self?.showTagDetails(ref, row: row) }
            item("Push Tag…") { [weak self] in self?.showTagDetails(ref, row: row) }
            if let operations {
                item("Delete Local Tag…") { operations.deleteLocalTag(ref) }
            }
        default:
            if let operations {
                Self.branchWriteItems(ref, operations: operations).forEach(menu.addItem)
                menu.addItem(.separator())
            }
            item("Copy Branch Name") { Pasteboard.copy(ref.shortName) }
            item("Copy SHA") { Pasteboard.copy((ref.commit ?? ref.object).hex(format)) }
            menu.addItem(.separator())
            let pinned = actions.isPinned(ref.fullName)
            item(pinned ? "Unpin" : "Pin to Left") { [weak self] in
                self?.actions.togglePin(ref.fullName)
                self?.outline.reloadItem(node)
            }
            item("Solo") { [weak self] in self?.actions.solo(ref.fullName) }
            item("Show in Graph") { [weak self] in self?.showInGraph(row: row) }
        }
    }
}

extension NavigatorViewController {
    /// Branch write actions shared by the navigator and graph label menus (design §3.6).
    static func branchWriteItems(_ ref: GitRef, operations: OperationsController) -> [NSMenuItem] {
        guard !operations.session.isBusy else { return [] }
        let current = operations.currentBranch ?? "HEAD"
        // Git writes the argument into its merge message ("Merge branch 'feature/x'"), so pass the short name
        // unless a tag or other ref makes it ambiguous.
        let source = operations.unambiguousName(for: ref)
        var items: [NSMenuItem] = []
        func add(_ title: String, _ action: @escaping () -> Void) {
            items.append(ClosureMenuItem(title: title, action: action))
        }
        if let oid = ref.commit?.hex(operations.refs?.format ?? .sha1) {
            let checkout = NSMenuItem(title: "Checkout", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            let branch = ClosureMenuItem(title: "Check Out \(ref.shortName)") { operations.checkout(ref: ref) }
            branch.state = ref.isHead ? .on : .off
            submenu.addItem(branch)
            submenu.addItem(
                ClosureMenuItem(title: "Detach HEAD at \(oid.prefix(7))…") { operations.switchTo(.detach(oid)) })
            checkout.submenu = submenu
            items.append(checkout)
        }
        switch ref.kind {
        case .local:
            let name = ref.shortName
            add("New Branch from \(name)…") { operations.newBranch(at: ref.fullName, label: name) }
            if !ref.isHead {
                items.append(.separator())
                add("Merge \(name) into \(current)…") { operations.merge(source: source, label: name) }
                add("Rebase \(current) onto \(name)…") { operations.rebase(onto: source, label: name) }
            }
            items.append(.separator())
            add("Pull \(name) (Fast-Forward Only)") { operations.pull(ref: ref) }
            add("Push \(name)") { operations.push(ref: ref) }
            if !ref.isHead {
                add("Fast-forward \(name) to \(current)") { operations.fastForward(ref) }
            }
            add("Rename \(name)…") { operations.rename(name) }
            if ref.upstream != nil || ref.upstreamGone {
                add("Unset Upstream") { operations.setUpstream(name, to: nil) }
            }
            add(ref.upstream == nil ? "Set Upstream…" : "Change Upstream…") { operations.setUpstream(for: name) }
            if !ref.isHead { add("Delete \(name)…") { operations.delete(branch: name) } }
            if let upstream = ref.upstream,
                let remote = operations.refs?.ref(named: "refs/remotes/\(upstream)")
            {
                add("Delete \(upstream) on Remote…") { operations.deleteRemote(ref: remote) }
                if !ref.isHead {
                    add("Delete \(name) and \(upstream)…") { operations.deleteBoth(local: ref, remote: remote) }
                }
            }
            if let remote = operations.webRemoteURL, let url = WebLink.map(remoteURL: remote, target: .branch(name)) {
                add("Copy Link to Branch") { Pasteboard.copy(url.absoluteString) }
            }
        case .remote:
            guard let branch = ref.remoteBranchName else { return [] }
            add("Pull \(ref.shortName) (Fast-Forward Only)") { operations.pull(ref: ref) }
            add("Push to \(ref.shortName)") { operations.push(ref: ref) }
            add("New Branch from \(ref.shortName)…") { operations.newBranch(at: ref.fullName, label: ref.shortName) }
            items.append(.separator())
            add("Merge \(ref.shortName) into \(current)…") {
                operations.merge(source: ref.fullName, label: ref.shortName)
            }
            add("Rebase \(current) onto \(ref.shortName)…") {
                operations.rebase(onto: ref.fullName, label: ref.shortName)
            }
            items.append(.separator())
            add("Delete \(ref.shortName) on Remote…") { operations.deleteRemote(ref: ref) }
            if let remote = operations.webRemoteURL, let url = WebLink.map(remoteURL: remote, target: .branch(branch)) {
                add("Copy Link to Branch") { Pasteboard.copy(url.absoluteString) }
            }
        case .tag:
            add("Tag Details and Actions…") { operations.manageTag(ref) }
            add("Push Tag…") { operations.manageTag(ref) }
            add("Delete Local Tag…") { operations.deleteLocalTag(ref) }
        case .other:
            break
        }
        if let oid = ref.commit?.hex(operations.refs?.format ?? .sha1) {
            items.append(.separator())
            add("Create Tag at \(ref.shortName)…") { operations.newTag(at: oid, label: ref.shortName) }
            add("Create Annotated Tag at \(ref.shortName)…") {
                operations.newTag(at: oid, label: ref.shortName, annotated: true)
            }
            add("Create Worktree from \(ref.shortName)…") { operations.createWorktree(at: oid) }
            add("Cherry-pick Commit") { operations.cherryPick([oid]) }
            items.append(operations.resetMenu(at: oid))
            add("Revert Commit") { operations.revert(oid) }
            add("Copy Commit SHA") { Pasteboard.copy(oid) }
            if let remote = operations.webRemoteURL, let url = WebLink.map(remoteURL: remote, target: .commit(oid)) {
                add("Copy Link to Commit") { Pasteboard.copy(url.absoluteString) }
            }
            add("Create Patch from Commit…") { operations.exportPatch(oid) }
        }
        for item in items { item.isEnabled = !operations.session.isBusy }
        return items
    }
}

/// ↩ shows the selected ref in the graph; ⌥⌘F focuses the filter.
final class NavigatorOutlineView: NSOutlineView {
    weak var controller: NavigatorViewController?

    static let sectionGap: CGFloat = Space.s4

    /// One container per section (0.0.2): a rounded, lightly filled shape behind each top-level section and
    /// the rows under it. Drawn here, behind the rows, so row reuse and selection are untouched.
    override func drawBackground(inClipRect clipRect: NSRect) {
        super.drawBackground(inClipRect: clipRect)
        // A light wash: the sidebar's glass shows through the containers.
        let fill = ColorToken.stateHover.nsColor.withAlphaComponent(
            ColorToken.stateHover.nsColor.alphaComponent * SidebarMetrics.cardOpacity)
        let stroke = ColorToken.borderSubtle.nsColor
        var row = 0
        while row < numberOfRows {
            guard level(forRow: row) == 0 else {
                row += 1
                continue
            }
            var last = row
            while last + 1 < numberOfRows, level(forRow: last + 1) > 0 { last += 1 }
            var rect = self.rect(ofRow: row).union(self.rect(ofRow: last))
            rect.origin.y += Self.sectionGap
            rect.size.height -= Self.sectionGap
            rect = pixelAligned(rect.insetBy(dx: Space.s3, dy: 0))
            if rect.intersects(clipRect) {
                let line = pixelAligned(Border.hairline)
                fill.setFill()
                NSBezierPath(roundedRect: rect, xRadius: Radius.md, yRadius: Radius.md).fill()
                stroke.setStroke()
                let border = NSBezierPath(
                    roundedRect: rect.insetBy(dx: line / 2, dy: line / 2), xRadius: Radius.md, yRadius: Radius.md)
                border.lineWidth = line
                border.stroke()
            }
            row = last + 1
        }
    }

    /// The containers follow the rows: redraw the background when rows are added, removed or resized.
    override func noteNumberOfRowsChanged() {
        super.noteNumberOfRowsChanged()
        needsDisplay = true
    }

    /// Jit's own show / hide buttons in place of the outline's, which starts between two pixels.
    override func makeView(withIdentifier identifier: NSUserInterfaceItemIdentifier, owner: Any?) -> NSView? {
        let view = super.makeView(withIdentifier: identifier, owner: owner)
        guard [NSOutlineView.disclosureButtonIdentifier, NSOutlineView.showHideButtonIdentifier].contains(identifier),
            let system = view as? NSButton, !(system is PixelAlignedDisclosureButton)
        else { return view }
        let button = PixelAlignedDisclosureButton()
        button.identifier = identifier
        button.target = system.target
        button.action = system.action
        button.autoresizingMask = system.autoresizingMask
        return button
    }

    /// The show / hide button of a row, a whole number of device pixels into the row. A new row is not in the window
    /// yet and stands where the table asked for it; then it moves to the nearest pixel, and the button with it.
    /// (Moving the button itself makes the outline place it again: a layout loop.)
    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        let origin = (rowView(atRow: row, makeIfNecessary: false)?.frame ?? rect(ofRow: row)).origin
        return pixelAligned(super.frameOfOutlineCell(atRow: row).offsetBy(dx: -origin.x, dy: -origin.y))
            .offsetBy(dx: origin.x, dy: origin.y)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pixelGridDidChange()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        pixelGridDidChange()
    }

    /// Row heights are whole device pixels (`heightOfRowByItem`): ask for them again when the pixel grid
    /// changes (workspace zoom, a move to a display with another backing scale).
    private func pixelGridDidChange() {
        guard window != nil, numberOfRows > 0 else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<numberOfRows))
        }
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 36 || event.keyCode == 76 {  // Return / Enter
            controller?.showInGraph(row: selectedRow)
        } else if modifiers == [.command, .option], event.charactersIgnoringModifiers == "f" {
            controller?.focusFilter()
        } else {
            super.keyDown(with: event)
        }
    }
}

extension NavigatorOutlineView: WorkspaceZoomAware {
    func canvasZoomDidChange() { pixelGridDidChange() }
}

/// A sidebar row that colors its own labels and symbols, white on the accent-colored selection.
///
/// The outline would do that for the cell's `textField` and `imageView`, in system colors meant to be blended with the
/// glass (see `PixelAlignedLabel`): without the blending its section titles are hardly visible.
class SidebarCellView: PixelAlignedTableCellView {
    private var colors: [ObjectIdentifier: (view: NSView, color: NSColor)] = [:]

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { if oldValue != backgroundStyle { colors.values.forEach(apply) } }
    }

    func paint(_ view: NSView, _ token: ColorToken) { paint(view, color: token.nsColor) }

    func paint(_ view: NSView, color: NSColor) {
        colors[ObjectIdentifier(view)] = (view, color)
        apply(view, color)
    }

    private func apply(_ view: NSView, _ color: NSColor) {
        let shown = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : color
        (view as? NSTextField)?.textColor = shown
        (view as? NSImageView)?.contentTintColor = shown
        for case let button as PixelAlignedSymbolButton in subviews {
            button.isOnSelection = backgroundStyle == .emphasized
        }
    }
}

/// Glyph, name, and trailing tracking info.
final class NavigatorCellView: SidebarCellView {
    private let icon = PixelAlignedImageView()
    private let addTag = PixelAlignedSymbolButton()
    private var createTag: (() -> Void)?
    private let title = PixelAlignedLabel(labelWithString: "")
    private let badge = PixelAlignedLabel(labelWithString: "")
    private let dot = NSView()
    private let pin = PixelAlignedImageView()
    /// Section titles sit in their container, below the gap at the top of a section row.
    private lazy var sectionOffset = title.centerYAnchor.constraint(
        equalTo: centerYAnchor, constant: PixelGrid.tieBreak)
    /// Section rows keep clear of the system's show / hide chevron at their trailing edge.
    private lazy var badgeTrailing = badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Space.s4)

    private lazy var titleToDot = dot.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: Space.s3)
    private lazy var pinToDot = pin.leadingAnchor.constraint(
        greaterThanOrEqualTo: dot.trailingAnchor, constant: Space.s3)
    private lazy var badgeToPin = badge.leadingAnchor.constraint(equalTo: pin.trailingAnchor, constant: Space.s2)
    private lazy var titleToBadge = badge.leadingAnchor.constraint(
        greaterThanOrEqualTo: title.trailingAnchor, constant: Space.s3)

    init() {
        super.init(frame: .zero)
        pin.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: nil)
        paint(pin, .textTertiary)
        pin.symbolConfiguration = .init(pointSize: 9, weight: .medium)
        addTag.symbolImage = NSImage(systemSymbolName: "plus", accessibilityDescription: "Create tag at HEAD")
        addTag.target = self
        addTag.action = #selector(addTagClicked)
        addTag.toolTip = "Create Tag at HEAD…"
        addTag.setAccessibilityLabel("Create tag at HEAD")
        for view in [icon, title, badge, dot, pin] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        addSubview(addTag)  // Placed by `layout()`.
        title.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        badge.font = TypeToken.caption.nsFont
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        badge.alignment = .right
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Space.s1 + PixelGrid.tieBreak),
            icon.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            sectionOffset,
            icon.widthAnchor.constraint(equalToConstant: IconSize.md),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: Space.s3),
            titleToDot,
            dot.centerYAnchor.constraint(equalTo: centerYAnchor, constant: PixelGrid.tieBreak),
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
            pinToDot,
            pin.centerYAnchor.constraint(equalTo: centerYAnchor, constant: PixelGrid.tieBreak),
            badgeToPin,
            badgeTrailing,
            badge.centerYAnchor.constraint(equalTo: title.centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func addTagClicked() { createTag?() }

    /// The action button is placed here, on whole device pixels, and not by constraints. A borderless button
    /// is taller than the rectangle Auto Layout centres (5 pt above, 3 pt below for the trash glyph); under a
    /// fractional workspace zoom that frame never settled: it flipped between two rounding results on every
    /// layout pass until AppKit gave up and aborted the app (90% zoom on a 1x display).
    override func layout() {
        super.layout()
        let side = IconSize.md + Space.s2
        let inset = Space.s4 + IconSize.md
        let x = userInterfaceLayoutDirection == .rightToLeft ? inset : bounds.maxX - inset - side
        // The same frame Auto Layout gave it: the button's own margins around a square centred on the title.
        let square = NSRect(x: x, y: title.frame.midY - side / 2, width: side, height: side)
        let target = pixelAligned(addTag.frame(forAlignmentRect: square))
        let current = addTag.frame
        let moved =
            abs(current.minX - target.minX) + abs(current.minY - target.minY) + abs(current.width - target.width)
            + abs(current.height - target.height)
        // Compared with a tolerance: the zoom's coordinate conversions carry rounding noise.
        if moved > 0.01 { addTag.frame = target }
    }

    func configure(
        _ node: NavigatorNode, pinned: Bool, canCreateTag: Bool = true, createTag: (() -> Void)? = nil,
        canDelete: Bool = false, deleteBranch: (() -> Void)? = nil,
        cleanUpBranches: (() -> Void)? = nil, createWorktree: (() -> Void)? = nil, refreshRemote: (() -> Void)? = nil
    ) {
        let worktreeHeader = node.kind == .section(.worktrees)
        titleToBadge.isActive = false
        NSLayoutConstraint.deactivate([titleToDot, pinToDot, badgeToPin])
        if worktreeHeader {
            titleToBadge.isActive = true
        } else {
            NSLayoutConstraint.activate([titleToDot, pinToDot, badgeToPin])
        }
        self.createTag = nil
        addTag.isHidden = true
        addTag.isEnabled = true
        var symbol = "plus"
        var actionLabel = "Create Tag at HEAD…"
        if node.kind == .section(.tags) {
            self.createTag = createTag
            addTag.isHidden = false
            addTag.isEnabled = canCreateTag
        } else if node.kind == .section(.worktrees) {
            self.createTag = createWorktree
            addTag.isHidden = false
            actionLabel = "Create Worktree…"
        } else if node.kind == .section(.local) || node.kind == .section(.remote) {
            self.createTag = cleanUpBranches
            addTag.isHidden = cleanUpBranches == nil
            symbol = "trash"
            actionLabel = "Clean Up Local Branches…"
        } else if case .remote = node.kind {
            self.createTag = refreshRemote
            addTag.isHidden = refreshRemote == nil
            symbol = "arrow.clockwise"
            actionLabel = "Fetch and Prune Remote Branches"
        } else if canDelete {
            self.createTag = deleteBranch
            addTag.isHidden = deleteBranch == nil
            symbol = "trash"
            actionLabel = "Delete Local Branch \(node.ref?.shortName ?? node.title)…"
        }
        addTag.symbolImage = NSImage(systemSymbolName: symbol, accessibilityDescription: actionLabel)
        addTag.toolTip = actionLabel
        addTag.setAccessibilityLabel(actionLabel)
        title.font = GraphTypography.sidebar
        paint(title, .textPrimary)
        paint(icon, .textSecondary)
        badge.stringValue = ""
        paint(badge, .textSecondary)
        dot.isHidden = true
        pin.isHidden = true
        icon.isHidden = false
        toolTip = nil
        if case .section = node.kind {
            badgeTrailing.constant = -(Space.s4 + IconSize.md + (addTag.isHidden ? 0 : IconSize.md + Space.s4))
            sectionOffset.constant = NavigatorOutlineView.sectionGap / 2 + PixelGrid.tieBreak
        } else {
            badgeTrailing.constant = -(Space.s4 + (addTag.isHidden ? 0 : IconSize.md * 2 + Space.s2 + Space.s3))
            sectionOffset.constant = PixelGrid.tieBreak
        }
        switch node.kind {
        case .section(let section):
            title.stringValue = section.rawValue
            title.font = GraphTypography.sidebarSection
            paint(title, .textSecondary)
            badge.stringValue = node.refCount > 0 ? "\(node.refCount)" : ""
            icon.image = NSImage(systemSymbolName: section.symbolName, accessibilityDescription: nil)
            setAccessibilityLabel("\(section.rawValue), \(node.refCount) items")
        case .remote(let name):
            title.stringValue = DisplayText.sanitize(name)
            icon.image = NSImage(systemSymbolName: "network", accessibilityDescription: nil)
            badge.stringValue = "\(node.refCount)"
            toolTip = "Cached remote-tracking branches. Fetch and Prune refreshes this list from \(name)."
            setAccessibilityLabel("Remote \(name)")
        case .folder:
            title.stringValue = DisplayText.sanitize(node.title)
            icon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            setAccessibilityLabel("Folder \(node.title)")
        case .worktree:
            break  // WorktreeNavigatorCell renders checkout rows.
        case .stash(let entry):
            title.stringValue = DisplayText.sanitize(entry.message)
            icon.image = NSImage(systemSymbolName: "tray", accessibilityDescription: nil)
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .abbreviated
            badge.stringValue = formatter.localizedString(for: entry.date, relativeTo: Date())
            toolTip =
                "\(entry.name)\(entry.branch.map { " · on \($0)" } ?? "")\(entry.hasUntracked ? " · includes untracked files" : "")"
            setAccessibilityLabel("Stash \(entry.message), \(entry.name), \(badge.stringValue)")
        case .note(let text):
            title.stringValue = text
            paint(title, .textTertiary)
            icon.isHidden = true
            setAccessibilityLabel(text)
        case .ref(let ref):
            title.stringValue = DisplayText.sanitize(node.title)
            toolTip = DisplayText.sanitize(ref.shortName)
            var spoken = ref.kind == .tag ? "Tag \(ref.shortName)" : "Branch \(ref.shortName)"
            switch ref.kind {
            case .tag:
                spoken = "\(ref.isAnnotatedTag ? "Annotated" : "Lightweight") tag \(ref.shortName)"
                icon.image = NSImage(
                    systemSymbolName: ref.isAnnotatedTag ? "tag.fill" : "tag", accessibilityDescription: nil)
                if ref.commit == nil {
                    badge.stringValue = "non-commit tag"
                    spoken += ", non-commit tag"
                }
            default:
                icon.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)
            }
            if ref.isHead && ref.kind == .local {
                title.font = GraphTypography.sidebarEmphasized
                dot.isHidden = false
                dot.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
                spoken += ", current branch"
            }
            if ref.upstreamGone {
                badge.stringValue = "upstream gone"
                paint(badge, .statusWarning)
                spoken += ", upstream gone"
            } else if ref.ahead + ref.behind > 0 {
                badge.stringValue = "↑\(ref.ahead) ↓\(ref.behind)"
                spoken += ", \(ref.ahead) ahead, \(ref.behind) behind"
            }
            if pinned {
                pin.isHidden = false
                spoken += ", pinned"
            }
            setAccessibilityLabel(spoken)
        }
    }
}

extension NavigatorNode.Section {
    /// The glyph before a section title: where its refs live.
    var symbolName: String {
        switch self {
        case .local: "laptopcomputer"
        case .remote: "cloud"
        case .tags: "tag"
        case .stashes: "tray.full"
        case .worktrees: "square.stack.3d.up"
        }
    }
}

extension NavigatorViewController: NSPopoverDelegate {
    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover, closed === tagPopover else { return }
        tagDetailsModel?.cancel(); tagDetailsModel = nil
        closed.contentViewController = nil
        tagPopover = nil
    }
}
