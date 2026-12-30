import AppKit
import Foundation
import GitCore
import Observation
import Services

/// State of the working-directory panel (design §3.1). Follows `RepositorySession.changedFiles` through
/// Observation (no polling) while active; rows are rebuilt off the main actor. Mutations go through
/// `RepositorySession` (write gate, then a status refresh).
@MainActor @Observable
final class WorkingDirectoryModel {
    let session: RepositorySession

    private(set) var list = WorkingDirectoryList.empty
    /// `true` until the first snapshot has been listed.
    private(set) var isLoading = true
    /// The 2pt hairline: shown only when a rebuild takes longer than 150 ms (design §3.1 Loading).
    private(set) var showsProgress = false
    private(set) var stats: [String: LineStats] = [:]
    private(set) var lastCommitSubject: String?
    /// The inline error banner (design §3.1 Error) and the action that Retry repeats.
    private(set) var banner: String?
    @ObservationIgnored private var retryAction: (() -> Void)?

    var filter = "" { didSet { if filter != oldValue { rebuildDisplay() } } }
    var sort: WDSort = .path { didSet { if sort != oldValue { rebuildDisplay() } } }
    var showsTree = false { didSet { if showsTree != oldValue { rebuildDisplay() } } }
    private(set) var collapsed: Set<String> = []
    var selection: Set<String> = [] {
        didSet {
            guard selection != oldValue else { return }
            // One file selected → its diff; nothing or several → no diff (design §3.1 click selects → diff).
            if selection.count == 1, let id = selection.first, let file = file(id: id) {
                openDiff(file)
            } else if selection.isEmpty {
                openDiff(nil)
            }
        }
    }
    @ObservationIgnored var openDiff: (WDFile?) -> Void = { _ in }
    /// Esc in the file list: closes an open diff (returns false when none is open, so Esc goes on up the chain).
    @ObservationIgnored var closeDiff: () -> Bool = { false }
    @ObservationIgnored var openBlame: (String) -> Void = { _ in }
    /// The section under a drag (drop highlight).
    var dropTarget: WDSection?

    /// Filtered, sorted (and in tree mode grouped) items per section.
    private(set) var display: [WDSection: [WDItem]] = [:]

    @ObservationIgnored var handle: RepositoryHandle? {
        didSet { if handle !== oldValue, isActive { updateStats() } }
    }
    @ObservationIgnored var openFileHistory: (String) -> Void = { _ in }
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var buildTask: Task<Void, Never>?
    @ObservationIgnored private var progressTask: Task<Void, Never>?
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    @ObservationIgnored private var subjectTask: Task<Void, Never>?
    @ObservationIgnored private var subjectFor: String?
    /// Rows on screen (row `onAppear`/`onDisappear`): line counts are computed for these only.
    @ObservationIgnored private var visible: Set<String> = []
    @ObservationIgnored private var pendingStats: Set<String> = []
    /// The file version each entry of `stats` was counted for (also kept when Git had no count for it).
    @ObservationIgnored private var counted: [String: FileStamp] = [:]
    /// What `list` was built from.
    @ObservationIgnored private var listed: ChangedFiles?
    @ObservationIgnored private var observing = false
    /// Paths of the files being dragged (set when a drag starts).
    @ObservationIgnored private var dragged: (section: WDSection, files: [WDFile])?

    /// The commit composer pinned under the file list (P3.10); set by the workbench.
    @ObservationIgnored var composer: CommitComposerModel?

    init(session: RepositorySession) {
        self.session = session
    }

    // MARK: Lifecycle

    /// The WIP row is selected: start following the changed files.
    func activate() {
        guard !isActive else { return }
        isActive = true
        observeChangedFiles()
        refresh()
    }

    /// Something else is selected: stop work; keep the last list for an instant re-display.
    func deactivate() {
        isActive = false
        buildTask?.cancel()
        statsTask?.cancel()
        statsTask = nil
        pendingStats = []
        progressTask?.cancel()
        showsProgress = false
    }

    private func observeChangedFiles() {
        guard !observing else { return }
        observing = true
        withObservationTracking {
            _ = session.changedFiles
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observing = false
                guard self.isActive else { return }
                self.observeChangedFiles()
                self.refresh()
            }
        }
    }

    /// Rebuilds the rows when the changed files differ from what is listed.
    private func refresh() {
        guard isActive, let changedFiles = session.changedFiles else { return }
        buildTask?.cancel()
        guard changedFiles != listed else {
            finishBuild()
            updateStats()
            return
        }
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            self.showsProgress = true
        }
        buildTask = Task { [weak self] in
            let list = await Task.detached(priority: .userInitiated) { WorkingDirectoryList(changedFiles) }.value
            guard let self, !Task.isCancelled else { return }
            self.listed = changedFiles
            self.apply(list)
            self.finishBuild()
        }
    }

    private func finishBuild() {
        progressTask?.cancel()
        showsProgress = false
    }

    private func apply(_ newList: WorkingDirectoryList) {
        let changed = newList != list
        list = newList
        isLoading = false
        if newList.isClean, let branch = session.status?.branch { loadLastCommitSubject(branch) }
        guard changed else { return }
        rebuildDisplay()
        // Selected rows that no longer exist (a staged file moved to Unstaged) drop out of the selection.
        let shown = Set(display.values.joined().map(\.id))
        selection = selection.filter { shown.contains($0) }
        updateStats()
        #if DEBUG
            // `-JitDiscardSheet <path>`: opens the discard sheet for an unstaged path (screenshots).
            // `-JitOpenDiff <path>`: selects that file so its diff opens (screenshots).
            if let path = UserDefaults.standard.string(forKey: "JitOpenDiff"), !debugDiffOpened,
                let file = newList.unstaged.first(where: { $0.path == path })
                    ?? newList.staged.first(where: { $0.path == path })
            {
                debugDiffOpened = true
                selection = [file.id]
            }
            // `-JitBlame <path>`: opens blame of the working-copy file (screenshots).
            if let path = UserDefaults.standard.string(forKey: "JitBlame"), !debugBlameOpened {
                debugBlameOpened = true
                openBlame(path)
            }
            if let path = UserDefaults.standard.string(forKey: "JitDiscardSheet"), !debugSheetShown,
                let file = newList.unstaged.first(where: { $0.path == path })
            {
                debugSheetShown = true
                requestDiscard([file])
            }
        #endif
    }

    @ObservationIgnored private var debugSheetShown = false
    @ObservationIgnored private var debugDiffOpened = false
    @ObservationIgnored private var debugBlameOpened = false

    var allFiles: [WDFile] { list.conflicts + list.staged + list.unstaged }

    func file(id: String) -> WDFile? { allFiles.first { $0.id == id } }

    func folder(id: String) -> WDFolder? {
        for items in display.values {
            for case .folder(let folder) in items where folder.id == id { return folder }
        }
        return nil
    }

    func items(_ section: WDSection) -> [WDItem] { display[section] ?? [] }

    func toggleFolder(_ folder: WDFolder) {
        if collapsed.contains(folder.id) { collapsed.remove(folder.id) } else { collapsed.insert(folder.id) }
        rebuildDisplay()
    }

    private func rebuildDisplay() {
        var next: [WDSection: [WDItem]] = [:]
        for section in WDSection.allCases {
            next[section] = WDDisplay.items(
                list.files(section), section: section, filter: filter, sort: sort, tree: showsTree,
                collapsed: collapsed, stats: stats)
        }
        display = next
    }

    private func loadLastCommitSubject(_ branch: BranchHeader) {
        guard let hex = branch.oid, subjectFor != hex, let handle else { return }
        subjectFor = hex
        subjectTask?.cancel()
        subjectTask = Task { [weak self] in
            guard let oid = ObjectID(hex: hex), let details = try? await handle.commitDetails(oid) else { return }
            guard let self, !Task.isCancelled else { return }
            self.lastCommitSubject = details.subject
        }
    }

    // MARK: Lazy line counts

    func rowAppeared(_ file: WDFile) {
        visible.insert(file.id)
        if needsCount(file) { requestStats(for: [file.id]) }
    }

    func rowDisappeared(_ file: WDFile) { visible.remove(file.id) }

    private func needsCount(_ file: WDFile) -> Bool {
        file.change != .untracked && file.section != .conflicts
            && (counted[file.id] == nil || counted[file.id] != file.stamp)
    }

    /// Recounts the files that changed since they were counted. A visible row keeps its old numbers until the new
    /// ones arrive; a row off screen loses them and is counted again when it appears.
    private func updateStats() {
        var wanted: Set<String> = []
        var current: Set<String> = []
        for file in allFiles {
            guard needsCount(file) else {
                current.insert(file.id)
                continue
            }
            // Sorted by size, a row that lost its count would jump to the end.
            if visible.contains(file.id) || (sort == .size && stats[file.id] != nil) { wanted.insert(file.id) }
        }
        counted = counted.filter { current.contains($0.key) }
        let kept = stats.filter { current.contains($0.key) || wanted.contains($0.key) }
        if kept.count != stats.count { stats = kept }
        requestStats(for: wanted)
    }

    /// Coalesces requests from rows appearing in the same layout pass into one Git call per side; requests made
    /// while Git runs wait for it and share the next call.
    private func requestStats(for ids: Set<String>) {
        pendingStats.formUnion(ids)
        guard statsTask == nil, !pendingStats.isEmpty, let handle else { return }
        statsTask = Task { [weak self] in
            await Task.yield()
            while let self, !Task.isCancelled, !self.pendingStats.isEmpty {
                await self.countPending(handle)
            }
            guard !Task.isCancelled else { return }
            self?.statsTask = nil
        }
    }

    private func countPending(_ handle: RepositoryHandle) async {
        let wanted = pendingStats
        pendingStats = []
        // The stamps are read before Git reads the files: a change in between gives the row a new stamp.
        let files = allFiles.filter { wanted.contains($0.id) && needsCount($0) }
        for section in [WDSection.staged, .unstaged] {
            let side = files.filter { $0.section == section }
            let paths = section == .staged ? side.flatMap(\.operationPaths) : side.map(\.path)
            guard !paths.isEmpty,
                let result = try? await handle.lineStats(staged: section == .staged, paths: paths),
                !Task.isCancelled
            else { continue }
            var next = stats
            for file in side {
                next[file.id] = result[file.path]
                counted[file.id] = file.stamp
            }
            if next != stats { stats = next }
        }
        if !Task.isCancelled, sort == .size { rebuildDisplay() }
    }

    // MARK: Actions

    /// Files a context-menu or keyboard action applies to: the clicked/selected rows, folders expanded
    /// to their files.
    func files(for ids: Set<String>) -> [WDFile] {
        var seen = Set<String>()
        var result: [WDFile] = []
        for id in ids {
            let files = folder(id: id)?.files ?? file(id: id).map { [$0] } ?? []
            for file in files where seen.insert(file.id).inserted { result.append(file) }
        }
        return result.sorted { $0.path < $1.path }
    }

    func stage(_ files: [WDFile]) {
        let paths = files.filter { $0.section == .unstaged }.flatMap(\.operationPaths)
        guard !paths.isEmpty else { return }
        run("stage") { session throws(GitCoreError) in try await session.stage(paths) }
    }

    func unstage(_ files: [WDFile]) {
        let paths = files.filter { $0.section == .staged }.flatMap(\.operationPaths)
        guard !paths.isEmpty else { return }
        run("unstage") { session throws(GitCoreError) in try await session.unstage(paths) }
    }

    /// Stages (or unstages) the file at `path` — the diff viewer's Stage File / Unstage File button.
    func setStaged(_ staged: Bool, path: String) {
        if staged {
            stage(list.unstaged.filter { $0.path == path })
        } else {
            unstage(list.staged.filter { $0.path == path })
        }
    }

    /// Asks to discard every unstaged change (the Unstaged header's trash button); confirmed in `DiscardSheet`.
    func requestDiscardAll() { requestDiscard(list.unstaged) }

    func stageAll() { stage(list.unstaged) }
    func unstageAll() { unstage(list.staged) }

    /// Space: stages the selected unstaged files and unstages the selected staged ones.
    func toggleSelection() {
        let files = files(for: selection)
        let toStage = files.filter { $0.section == .unstaged }
        let toUnstage = files.filter { $0.section == .staged }
        if !toStage.isEmpty { stage(toStage) }
        if !toUnstage.isEmpty { unstage(toUnstage) }
    }

    private func run(
        _ verb: String, _ body: @escaping @MainActor (RepositorySession) async throws(GitCoreError) -> Void
    ) {
        banner = nil
        retryAction = nil
        let session = self.session
        Task { [weak self] in
            do throws(GitCoreError) {
                try await body(session)
            } catch .cancelled {
                return
            } catch {
                guard let self else { return }
                self.banner = Self.message(for: error, verb: verb)
                self.retryAction = { [weak self] in self?.run(verb, body) }
            }
        }
    }

    static func message(for error: GitCoreError, verb: String) -> String {
        switch error {
        case .staleSnapshot(let summary):
            summary
        case .indexLocked:
            "Index is locked by another Git process (.git/index.lock). Jit never removes lock files; retry when it finishes."
        default:
            "Couldn’t \(verb): \(error.summary)"
        }
    }

    func retry() {
        let action = retryAction
        banner = nil
        retryAction = nil
        action?()
    }

    func dismissBanner() {
        banner = nil
        retryAction = nil
    }

    var canRetry: Bool { retryAction != nil }

    // MARK: Discard (P3.2)

    /// What the confirmation sheet shows (design §3.2). Tokens are taken when the sheet opens; the
    /// discard refuses if any file changed after that.
    struct DiscardRequest: Identifiable {
        let id = UUID()
        let files: [WDFile]
        let items: [DiscardItem]
        /// Line preview of the first file (design §3.2: first 20 lines).
        let preview: DiscardPreview?
        let repository: String
        let branch: String?

        var trackedCount: Int { items.filter { !$0.token.isUntracked }.count }
        var untrackedCount: Int { items.filter { $0.token.isUntracked }.count }
    }

    private(set) var discardRequest: DiscardRequest?
    @ObservationIgnored var recovery = RecoveryStore()

    /// Files the context menu offers "Discard Changes…" for: working-tree changes, not submodules.
    static func discardable(_ files: [WDFile]) -> [WDFile] {
        files.filter { $0.section == .unstaged && $0.submodule == nil }
    }

    /// Reads tokens and the preview, then shows the confirmation sheet. Never discards by itself.
    func requestDiscard(_ files: [WDFile]) {
        let targets = Self.discardable(files)
        guard !targets.isEmpty, let handle else { return }
        let repository = (topLevel as NSString).lastPathComponent
        let branch = session.status?.branch.head
        Task { [weak self] in
            do throws(GitCoreError) {
                var items: [DiscardItem] = []
                for file in targets { items.append(DiscardItem(token: try await handle.discardToken(for: file.path))) }
                let preview = try await handle.discardPreview(for: items[0].token)
                guard let self else { return }
                self.discardRequest = DiscardRequest(
                    files: targets, items: items, preview: preview, repository: repository, branch: branch)
            } catch .cancelled {
                return
            } catch {
                self?.banner = Self.message(for: error, verb: "discard")
            }
        }
    }

    func cancelDiscard() { discardRequest = nil }

    func confirmDiscard() {
        guard let request = discardRequest else { return }
        discardRequest = nil
        let hooks = recovery.discardHooks(repository: topLevel, branch: request.branch)
        // A stale token is not retried: the user must look again at what would be lost.
        runOnce("discard") { session throws(GitCoreError) in _ = try await session.discard(request.items, hooks: hooks)
        }
    }

    private func runOnce(
        _ verb: String, _ body: @escaping @MainActor (RepositorySession) async throws(GitCoreError) -> Void
    ) {
        banner = nil
        retryAction = nil
        let session = self.session
        Task { [weak self] in
            do throws(GitCoreError) {
                try await body(session)
            } catch .cancelled {
                return
            } catch {
                self?.banner = Self.message(for: error, verb: verb)
            }
        }
    }

    // MARK: Drag and drop between Staged and Unstaged

    static let dragPrefix = "jit-working-directory:"

    /// Called lazily when a drag starts on `file`: drags the selection if the row is part of it.
    func beginDrag(_ file: WDFile) -> String {
        let ids = selection.contains(file.id) ? selection : [file.id]
        let files = files(for: ids).filter { $0.section == file.section }
        dragged = (file.section, files.isEmpty ? [file] : files)
        return Self.dragPrefix + file.id
    }

    /// A drop of our own drag payload onto `section`. Returns `false` (no-op) for anything else.
    @discardableResult
    func drop(_ payloads: [String], into section: WDSection) -> Bool {
        dropTarget = nil
        guard payloads.contains(where: { $0.hasPrefix(Self.dragPrefix) }), let dragged, dragged.section != section
        else { return false }
        self.dragged = nil
        switch (dragged.section, section) {
        case (.unstaged, .staged): stage(dragged.files)
        case (.staged, .unstaged): unstage(dragged.files)
        default: return false
        }
        return true
    }

    // MARK: Files on disk

    var topLevel: String { session.info?.topLevel ?? session.path }

    func url(_ file: WDFile) -> URL { URL(fileURLWithPath: topLevel).appendingPathComponent(file.path) }

    func openInEditor(_ files: [WDFile]) {
        let urls = files.map(url).filter { FileManager.default.fileExists(atPath: $0.path) }
        for url in urls { NSWorkspace.shared.open(url) }
    }

    func revealInFinder(_ files: [WDFile]) {
        let urls = files.map(url).filter { FileManager.default.fileExists(atPath: $0.path) }
        if urls.isEmpty {
            RepositoryActions.revealInFinder(topLevel)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    func copyPaths(_ files: [WDFile], relative: Bool) {
        let text = files.map { relative ? $0.path : url($0).path }.joined(separator: "\n")
        RepositoryActions.copyPath(text)
    }
}
