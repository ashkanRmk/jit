import AppKit
import DesignSystem
import Foundation
import GitCore
import Services
import Testing

@testable import Features

/// 0.0.2: column order / visibility / widths, ref label glyphs and tooltips, file path layout.
@Suite struct GraphColumnLayoutTests {
    @Test func defaultsShowEveryColumnButTheDateInOrder() {
        let layout = GraphColumnLayout()
        #expect(layout.order == [.refs, .graph, .subject, .author, .date, .sha])
        // 0.0.3: rows carry a time tag instead of a date column.
        #expect(layout.hidden == [.date])
        #expect(layout.widths[.graph] == nil)
        #expect(layout.width(.author) == 150)
    }

    @Test func roundTripsOrderHiddenAndWidths() {
        var layout = GraphColumnLayout()
        layout.order = [.subject, .refs, .graph, .date, .author, .sha]
        layout.setHidden(.sha, true)
        layout.widths[.author] = 210
        #expect(GraphColumnLayout(json: layout.json) == layout)
    }

    @Test func readsTheWidthOnlyFormatSavedBefore002() {
        let layout = GraphColumnLayout(json: .object(["author": .number(180), "refs": .number(20)]))
        #expect(layout.width(.author) == 180)
        // Never below the column's minimum.
        #expect(layout.width(.refs) == GraphColumnLayout.Column.refs.minWidth)
        #expect(layout.order == GraphColumnLayout.Column.allCases)
    }

    @Test func unknownAndMissingColumnsAreRepaired() {
        let layout = GraphColumnLayout(
            json: .object(["order": .array([.string("sha"), .string("bogus"), .string("sha"), .string("subject")])]))
        #expect(Set(layout.order) == Set(GraphColumnLayout.Column.allCases))
        #expect(layout.order.count == GraphColumnLayout.Column.allCases.count)
        #expect(layout.order.firstIndex(of: .sha) ?? 9 < layout.order.firstIndex(of: .subject) ?? 0)
    }

    @Test func theMessageColumnCannotBeHidden() {
        var layout = GraphColumnLayout()
        layout.setHidden(.subject, true)
        #expect(!layout.hidden.contains(.subject))
        let restored = GraphColumnLayout(json: .object(["hidden": .array([.string("subject"), .string("date")])]))
        #expect(restored.hidden == [.date])
    }

    @Test func layoutsSavedBefore003HideTheDateOnce() {
        // No version: saved by 0.0.2, which showed the date column.
        let old = GraphColumnLayout(json: .object(["hidden": .array([.string("sha")])]))
        #expect(old.hidden == [.date, .sha])
        // Saved by 0.0.3 with the date switched back on: it stays on.
        var current = GraphColumnLayout()
        current.setHidden(.date, false)
        #expect(GraphColumnLayout(json: current.json).hidden.isEmpty)
    }

    @Test func aDraggedGraphWidthIsSaved() {
        var layout = GraphColumnLayout()
        layout.widths[.graph] = 132
        #expect(GraphColumnLayout(json: layout.json).widths[.graph] == 132)
    }

    /// Up to 0.1.9 a zoom change saved the table's rounded widths as if the user had chosen them.
    @Test func widthsThatCameFromTheZoomAreForgotten() {
        func widths(_ version: Double, _ saved: [String: JSONValue]) -> [GraphColumnLayout.Column: CGFloat] {
            GraphColumnLayout(json: .object(["version": .number(version), "widths": .object(saved)])).widths
        }
        let saved: [String: JSONValue] = [
            "refs": .number(144.667), "author": .number(151), "graph": .number(82.4), "sha": .number(98.5),
            "date": .number(140),
        ]
        #expect(widths(2, saved) == [.sha: 98.5, .date: 140])
        #expect(widths(3, saved).count == 5)
    }

    @Test func timeBucketsGroupByHourDayWeekThenMonth() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let month = DateFormatter()
        month.locale = Locale(identifier: "en_US_POSIX")
        month.dateFormat = "MMM yyyy"
        func bucket(_ seconds: TimeInterval) -> String {
            GraphRowCache.timeBucket(for: now.addingTimeInterval(-seconds), now: now, month: month)
        }
        #expect(bucket(120) == "in the last hour")
        #expect(bucket(-30) == "in the last hour")
        #expect(bucket(3_700) == "1 hour ago")
        #expect(bucket(7 * 3_600 + 5) == "7 hours ago")
        #expect(bucket(30 * 3_600) == "yesterday")
        #expect(bucket(3 * 86_400 + 9) == "3 days ago")
        #expect(bucket(8 * 86_400) == "1 week ago")
        #expect(bucket(20 * 86_400) == "2 weeks ago")
        #expect(bucket(200 * 86_400) == month.string(from: now.addingTimeInterval(-200 * 86_400)))
    }

    @MainActor @Test func aSavedScopeIsIgnored() {
        let model = GraphViewModel()
        model.scope = .current
        model.restore(from: [GraphViewModel.scopeKey: .string("local")])
        #expect(model.scope == .all)
    }

    @Test func wideLayoutKeepsPreferredWidthsAndGivesTheRestToTheMessage() {
        var layout = GraphColumnLayout()
        layout.setHidden(.date, false)
        let fitted = layout.fitted(available: 1200, fixed: [.graph: 80])
        #expect(fitted.autoHidden.isEmpty)
        #expect(fitted.widths[.author] == 150)
        let rest: CGFloat = 644  // 1200 − 150 − 80 − 150 − 104 − 72
        #expect(fitted.widths[.subject] == rest)
    }

    @Test func narrowLayoutHidesTheShaThenNarrowsAuthorDateAndBranch() {
        var layout = GraphColumnLayout()
        layout.setHidden(.date, false)
        let fitted = layout.fitted(available: 560, fixed: [.graph: 80])
        #expect(fitted.autoHidden == [.sha])
        #expect(fitted.widths[.sha] == nil)
        #expect(fitted.widths[.author] == GraphColumnLayout.Column.author.minWidth)
        // The branch column is the last to give up width.
        #expect(fitted.widths[.refs] ?? 0 > GraphColumnLayout.Column.refs.minWidth)
        #expect(fitted.widths.values.reduce(0, +) <= 560)
    }

    @Test func draggedBranchWidthIsExactEvenWhenTheWindowIsNarrow() {
        for width: CGFloat in [41, 73, 137, 350, 700] {
            var layout = GraphColumnLayout()
            layout.widths[.refs] = width
            let restored = GraphColumnLayout(json: layout.json)
            for available: CGFloat in [360, 560, 1200] {
                #expect(restored.fitted(available: available).widths[.refs] == width)
            }
        }
    }

    @Test func hiddenColumnsTakeNoWidth() {
        var layout = GraphColumnLayout()
        layout.setHidden(.author, true)
        layout.setHidden(.date, true)
        let fitted = layout.fitted(available: 800, fixed: [.graph: 80])
        #expect(fitted.widths[.author] == nil)
        let rest: CGFloat = 498  // 800 − 150 − 80 − 72
        #expect(fitted.widths[.subject] == rest)
    }
}

@Suite struct RefLabelGlyphTests {
    @MainActor static func style() throws -> GraphStyle {
        let style = GraphStyle(density: .comfortable)
        _ = style.update(appearance: try #require(NSAppearance(named: .aqua)))
        return style
    }

    @MainActor @Test func upstreamNameIsKeptForTheCloudTooltip() {
        let commit = testObjectID("d")
        let refs = RefSnapshot(
            head: .branch(name: "main", commit: commit),
            refs: [
                GitRef(
                    fullName: "refs/heads/main", kind: .local, object: commit, commit: commit, upstream: "origin/main",
                    isHead: true),
                GitRef(fullName: "refs/remotes/origin/main", kind: .remote, object: commit, commit: commit),
            ], format: .sha1, revision: 7)
        #expect(GraphRowCache.labels(for: refs)[commit]?.first?.upstream == "origin/main")
    }

    static let pixels = GraphPixels(.comfortable, height: 32, scale: 2)

    @MainActor @Test func localAndRemoteBranchHasAComputerAndACloudRegion() throws {
        let painter = PillPainter(style: try Self.style(), slot: 1)
        let label = RefLabel(
            kind: .localWithUpstream(remote: "origin", isCurrent: false), text: "main", fullName: "refs/heads/main",
            upstream: "origin/main")
        let width = painter.width(label)
        let regions = painter.regions(label, at: 10, pixels: Self.pixels, width: width)
        #expect(regions.map(\.toolTip) == ["Local branch main", "origin/main", "main — local and origin/main"])
        // Regions tile the pill left to right without overlapping.
        #expect(regions.first?.rect.minX == 10)
        #expect(regions.last?.rect.maxX == 10 + width)
        for (a, b) in zip(regions, regions.dropFirst()) { #expect(a.rect.maxX <= b.rect.minX + 0.01) }
    }

    @MainActor @Test func remoteOnlyBranchDropsTheRemotePrefixFromThePill() throws {
        let painter = PillPainter(style: try Self.style(), slot: 0)
        let remote = RefLabel(kind: .remote, text: "origin/feature/x", fullName: "refs/remotes/origin/feature/x")
        let plain = RefLabel(kind: .remote, text: "upstream-fork/feature/x", fullName: "x")
        // "origin/" is not drawn: the cloud glyph says it is remote, the tooltip says which remote.
        #expect(painter.width(remote) == painter.width(plain))
        let regions = painter.regions(remote, at: 0, pixels: Self.pixels, width: painter.width(remote))
        #expect(regions.first?.toolTip == "origin/feature/x")
    }

    @MainActor @Test func narrowCurrentBranchPillKeepsItsNameBeforeItsIcons() throws {
        let style = try Self.style()
        let painter = PillPainter(style: style, slot: 0)
        let label = RefLabel(
            kind: .localWithUpstream(remote: "origin", isCurrent: true), text: "master",
            fullName: "refs/heads/master", upstream: "origin/master")
        // At the refs column's minimum width, +N leaves only this much room for the first pill.
        let regions = painter.regions(label, at: 4, pixels: Self.pixels, width: 52)
        #expect(regions.count == 1)
        #expect(regions.first?.toolTip == "master — local and origin/master")
        #expect(regions.first?.rect.width == 52)
        // Full-width expansion retains the original checkmark, laptop and cloud tooltips.
        #expect(
            painter.regions(label, at: 4, pixels: Self.pixels, width: painter.width(label)).map(\.toolTip)
                == ["Checked out", "Local branch master", "origin/master", "master — local and origin/master"])
    }

    @MainActor @Test func relatedBranchKeepsExistingTagInItsOriginalPosition() throws {
        let style = try Self.style()
        let cell = RefsCellView(frame: NSRect(x: 0, y: 0, width: 150, height: 32))
        cell.style = style
        let tag = RefLabel(kind: .tag, text: "v1.0", fullName: "refs/tags/v1.0")
        let branch = RefLabel(kind: .historical, text: "feature/topic", fullName: nil)
        cell.content = .init(labels: [tag], ghost: branch, ghostStrength: RefsCellView.ghostHovered)
        let image = try #require(cell.bitmapImageRepForCachingDisplay(in: cell.bounds))
        cell.cacheDisplay(in: cell.bounds, to: image)
        #expect(cell.pillFrames.first?.0 == tag)
        #expect(cell.pillFrames.count == 2)
        #expect(cell.content.labels == [tag])
    }

    /// A long message ends before the row's age instead of running under it; a row without an age keeps its full width.
    @MainActor @Test(arguments: [Density.compact, .comfortable])
    func aMessageEndsBeforeTheAgeOfItsRow(_ density: Density) throws {
        let style = GraphStyle(density: density)
        _ = style.update(appearance: try #require(NSAppearance(named: .aqua)))
        for width in [GraphColumnLayout.Column.subject.minWidth, 220, 700] {
            let cell = SubjectCellView(frame: NSRect(x: 0, y: 0, width: width, height: style.metrics.rowHeight))
            cell.style = style
            cell.content = .init(subject: String(repeating: "A long message. ", count: 20))
            #expect(cell.timeTagFrame == nil)
            #expect(cell.textRect(style.subjectFont).maxX == width - Space.s2)
            for age in ["yesterday", "in the last hour", "September 2026"] {
                cell.content.timeTag = age
                let tag = try #require(cell.timeTagFrame)
                let text = cell.textRect(style.subjectFont)
                #expect(text.maxX <= tag.minX, "\(age) at \(width)")
                #expect(text.width > 40, "\(age) at \(width)")
                #expect(cell.bounds.contains(tag), "\(age) at \(width)")
            }
        }
    }

    @MainActor @Test func hoverViewShowsEveryLabelInFull() throws {
        let style = try Self.style()
        let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 900, height: 200))
        let labels = [
            RefLabel(kind: .current, text: "main", fullName: "refs/heads/main"),
            RefLabel(kind: .local, text: "feature/a-rather-long-branch-name", fullName: "refs/heads/feature/a"),
            RefLabel(kind: .tag, text: "v1.0.0", fullName: "refs/tags/v1.0.0"),
        ]
        style.reduceMotion = true
        let hover = RefsHoverView()
        let cell = NSRect(x: 0, y: 32, width: 96, height: 32)
        hover.show(
            row: 1, labels: labels, slot: 0, isSelected: false, style: style, cellFrame: cell, maxWidth: 900, in: table)
        #expect(hover.row == 1)
        #expect(!hover.isHidden)
        #expect(hover.frame.width == RefsHoverView.naturalWidth(labels, style: style, slot: 0))
        #expect(hover.frame.width > cell.width)
        #expect(hover.pillFrames.map(\.0) == labels)
        let painter = PillPainter(style: style, slot: 0)
        for (label, frame) in hover.pillFrames { #expect(frame.width == painter.width(label)) }
        let tag = hover.pillFrames[2].1
        #expect(hover.label(at: NSPoint(x: tag.midX, y: tag.midY)) == labels[2])
        hover.hide(animated: false)
        #expect(hover.isHidden)
    }

    @MainActor @Test func hoverOverlayStaysAboveTableRowsAfterReuseAndScroll() throws {
        let style = try Self.style()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 120))
        let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        scroll.documentView = table
        let hover = RefsHoverView()
        let labels = [
            RefLabel(
                kind: .remote, text: "origin/feat/machine-client-guard",
                fullName: "refs/remotes/origin/feat/machine-client-guard"),
            RefLabel(kind: .tag, text: "7.12.0", fullName: "refs/tags/7.12.0"),
        ]
        let cell = NSRect(x: 0, y: 64, width: 150, height: 32)
        hover.show(
            row: 2, labels: labels, slot: 0, isSelected: false, style: style,
            cellFrame: cell, maxWidth: 600, in: table)
        // NSTableView adds/reorders its row views during scrolling and reuse. None may cover the overlay.
        table.addSubview(NSView(frame: cell))
        #expect(hover.superview === scroll.contentView)
        #expect(scroll.contentView.subviews.last === hover)
        #expect(
            hover.convert(hover.bounds, to: table)
                == NSRect(
                    x: cell.minX, y: cell.minY,
                    width: RefsHoverView.naturalWidth(labels, style: style, slot: 0), height: cell.height))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 32))
        #expect(hover.convert(hover.bounds, to: table).minY == cell.minY)
        let tag = try #require(hover.pillFrames.last)
        #expect(hover.label(at: NSPoint(x: tag.1.midX, y: tag.1.midY)) == labels.last)
    }

    @MainActor @Test func hoverViewNeverGrowsPastTheTable() throws {
        let style = try Self.style()
        style.reduceMotion = true
        let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let long = RefLabel(kind: .local, text: String(repeating: "very-long-", count: 12), fullName: "x")
        let hover = RefsHoverView()
        hover.show(
            row: 0, labels: [long, long], slot: 0, isSelected: true, style: style,
            cellFrame: NSRect(x: 0, y: 0, width: 96, height: 32), maxWidth: 300, in: table)
        #expect(hover.frame.width == 300)
        #expect(hover.pillFrames.allSatisfy { $0.1.maxX <= 300 })
    }
}

@Suite struct FilePathLayoutTests {
    @Test func everythingFitsUntouched() {
        let widths = FilePathLayout.widths(available: 300, folders: 120, name: 100)
        #expect(widths.folders == 120)
        #expect(widths.name == 100)
    }

    @Test func foldersShortenAndTheNameStaysWhole() {
        let widths = FilePathLayout.widths(available: 200, folders: 160, name: 120)
        #expect(widths.name == 120)
        #expect(widths.folders == 80)
    }

    @Test func foldersDisappearWhenOnlyASliverIsLeft() {
        let widths = FilePathLayout.widths(available: 140, folders: 160, name: 120)
        #expect(widths.folders == 0)
        #expect(widths.name == 120)
    }

    @Test func aNameWiderThanTheRowTakesTheWholeRow() {
        let widths = FilePathLayout.widths(available: 90, folders: 160, name: 120)
        #expect(widths.folders == 0)
        #expect(widths.name == 90)
    }

    @Test func shortFoldersThatFitAreKept() {
        // "a/" is narrower than the minimum, but it fits whole: nothing to hide.
        let widths = FilePathLayout.widths(available: 200, folders: 14, name: 120)
        #expect(widths.folders == 14)
    }
}
