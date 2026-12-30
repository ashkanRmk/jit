import AppKit
import DesignSystem
import Foundation
import GitCore
import Testing

@testable import Features

/// A 40-hex-digit object id made of one repeated digit (no force unwrap: swift-format's NeverForceUnwrap).
func testObjectID(_ digit: Character) -> ObjectID {
    guard let id = ObjectID(hex: String(repeating: digit, count: 40)) else { preconditionFailure("invalid hex digit") }
    return id
}

@Suite struct NavigatorTreeBuilderTests {
    static func ref(_ name: String, head: Bool = false, ahead: Int = 0, behind: Int = 0) -> GitRef {
        let kind: GitRef.Kind =
            name.hasPrefix("refs/heads/") ? .local : name.hasPrefix("refs/remotes/") ? .remote : .tag
        let oid = testObjectID("a")
        return GitRef(fullName: name, kind: kind, object: oid, commit: oid, ahead: ahead, behind: behind, isHead: head)
    }

    static func snapshot(_ refs: [GitRef], head: HeadState = .unborn(branch: "main")) -> RefSnapshot {
        RefSnapshot(head: head, refs: refs, format: .sha1, revision: 1)
    }

    func titles(_ nodes: [NavigatorNode]) -> [String] { nodes.map(\.title) }

    @Test func groupsByHierarchyAndCollapsesSingleChildFolders() {
        let refs = Self.snapshot(
            [
                Self.ref("refs/heads/feature/ui/tabs"), Self.ref("refs/heads/main", head: true),
                Self.ref("refs/heads/fix/a"), Self.ref("refs/heads/fix/b"),
            ], head: .branch(name: "main", commit: .zero))
        let local = NavigatorTreeBuilder.build(refs)[0]
        #expect(local.title == "Local")
        #expect(titles(local.children) == ["main", "feature/ui", "fix"])
        #expect(titles(local.children[1].children) == ["tabs"])
        #expect(titles(local.children[2].children) == ["a", "b"])
        #expect(local.refCount == 4)
    }

    @Test func naturalSortCurrentFirst() {
        let refs = Self.snapshot(
            [
                Self.ref("refs/heads/f-10"), Self.ref("refs/heads/f-2"), Self.ref("refs/heads/zeta", head: true),
                Self.ref("refs/heads/F-1"),
            ], head: .branch(name: "zeta", commit: .zero))
        let local = NavigatorTreeBuilder.build(refs)[0]
        #expect(titles(local.children) == ["zeta", "F-1", "f-2", "f-10"])
    }

    @Test func remotesGroupedPerRemoteAndTagsNote() {
        let refs = Self.snapshot([
            Self.ref("refs/heads/main"), Self.ref("refs/remotes/origin/main"), Self.ref("refs/remotes/upstream/dev"),
        ])
        let sections = NavigatorTreeBuilder.build(refs)
        #expect(titles(sections) == ["Local", "Remote", "Tags", "Worktrees"])
        #expect(titles(sections[1].children) == ["origin", "upstream"])
        #expect(titles(sections[1].children[0].children) == ["main"])
        #expect(sections[2].children.first?.kind == .note("No tags"))
    }

    @Test func noRemotesHidesSectionAndUnbornShowsNote() {
        let sections = NavigatorTreeBuilder.build(Self.snapshot([]))
        #expect(titles(sections) == ["Local", "Tags", "Worktrees"])
        #expect(sections[0].children.first?.kind == .note("main — no commits"))
    }

    @Test func filterKeepsMatchesAndExpandsTheirFolders() {
        let refs = Self.snapshot([Self.ref("refs/heads/feature/ui/tabs"), Self.ref("refs/heads/main")])
        let sections = NavigatorTreeBuilder.build(refs, filter: "ftabs")
        #expect(sections.count == 1)
        #expect(sections[0].refCount == 1)
        let ids = sections[0].expandableIDs { FuzzyMatch.matches("ftabs", $0.shortName) }
        #expect(ids.contains("section/Local"))
        #expect(ids.contains("section/Local/feature/ui"))
    }

    @Test func navigator10kBranchesBuildUnder50ms() {
        var refs: [GitRef] = []
        for index in 0..<10_000 {
            refs.append(Self.ref("refs/heads/team\(index % 50)/topic\(index % 7)/feature-\(index)"))
        }
        let snapshot = Self.snapshot(refs)
        let started = ContinuousClock.now
        let sections = NavigatorTreeBuilder.build(snapshot)
        let elapsed = ContinuousClock.now - started
        print("navigator 10k build: \(elapsed)")
        #expect(sections[0].refCount == 10_000)
        #if DEBUG
            #expect(elapsed < .milliseconds(750))
        #else
            #expect(elapsed < .milliseconds(50))
        #endif
    }
}

@Suite struct NavigatorFilterTests {
    @Test func fuzzySubsequence() {
        #expect(FuzzyMatch.matches("ftb", "feature/tabs"))
        #expect(FuzzyMatch.matches("FEAT", "feature/x"))
        #expect(!FuzzyMatch.matches("bft", "feature/tabs"))
        #expect(FuzzyMatch.matches("", "anything"))
    }
}

@Suite struct DisplayTextTests {
    @Test func controlCharactersBecomeVisible() {
        #expect(DisplayText.sanitize("a\u{1B}[31mb") == "a\u{241B}[31mb")
        #expect(DisplayText.sanitize("tab\there") == "tab\u{2409}here")
    }

    @Test func bidiOverridesNeutralised() {
        let sanitized = DisplayText.sanitize("evil\u{202E}txt.exe")
        #expect(!sanitized.unicodeScalars.contains { $0.value == 0x202E })
        #expect(sanitized.hasPrefix("\u{2068}"))
        #expect(DisplayText.sanitize("שלום").hasPrefix("\u{2068}"))
        #expect(DisplayText.sanitize("plain") == "plain")
    }
}

@Suite struct LaneGeometryTests {
    @Test func laneXAndCompression() {
        let metrics = GraphMetrics.comfortable
        #expect(metrics.laneX(0) == metrics.leadingInset + metrics.laneSpacing / 2)
        #expect(metrics.laneX(1) - metrics.laneX(0) == metrics.laneSpacing)
        let last = metrics.laneX(metrics.maxVisibleLanes - 1)
        #expect(metrics.laneX(metrics.maxVisibleLanes) - last < metrics.laneSpacing)
        #expect(
            metrics.laneX(metrics.maxVisibleLanes + 1) - metrics.laneX(metrics.maxVisibleLanes)
                == metrics.compressedLaneSpacing)
        #expect(metrics.columnWidth(lanes: 2) == metrics.leadingInset * 2 + metrics.laneSpacing * 2)
    }

    /// Every edge of the discs, bars, lines and pills is on a device pixel at every zoom, density and display.
    @Test func geometryIsWholeDevicePixels() {
        for metrics in [GraphMetrics.compact, .comfortable] {
            for display: CGFloat in [1, 2] {
                for zoom: CGFloat in [0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5] {
                    let scale = display * zoom
                    // Row heights are aligned before they get here.
                    let height = (metrics.rowHeight * scale).rounded() / scale
                    let pixels = GraphPixels(metrics, height: height, scale: scale)
                    let x = pixels.center(metrics.laneX(3))
                    #expect(abs(x - metrics.laneX(3)) <= 0.5 / scale + 0.0001)
                    #expect(abs(pixels.mid - height / 2) <= 0.5 / scale + 0.0001)
                    #expect(abs(pixels.nodeDiameter - metrics.nodeDiameter) <= 1 / scale + 0.0001)
                    let connector = pixels.connector(from: 0, to: x)
                    for (name, edge) in [
                        ("disc left", x - pixels.nodeDiameter / 2),
                        ("disc top", pixels.mid - pixels.nodeDiameter / 2),
                        ("line left", x - pixels.edgeWidth / 2),
                        ("merge top", pixels.mid - pixels.mergeDotDiameter / 2),
                        ("ring", pixels.nodeRing), ("pill top", pixels.mid - pixels.pillHeight / 2),
                        ("pill bottom", pixels.mid + pixels.pillHeight / 2), ("connector", connector.minY),
                        ("connector height", connector.height),
                    ] {
                        let device = edge * scale
                        #expect(abs(device - device.rounded()) < 0.0001, "\(name) at \(zoom) × \(display)")
                    }
                }
            }
        }
    }
}

@Suite struct RefLabelTests {
    @MainActor @Test func localAndUpstreamCombineCurrentFirst() {
        let commit = testObjectID("b")
        let refs = RefSnapshot(
            head: .branch(name: "main", commit: commit),
            refs: [
                GitRef(fullName: "refs/heads/aaa", kind: .local, object: commit, commit: commit),
                GitRef(
                    fullName: "refs/heads/main", kind: .local, object: commit, commit: commit, upstream: "origin/main",
                    isHead: true),
                GitRef(fullName: "refs/remotes/origin/main", kind: .remote, object: commit, commit: commit),
                GitRef(fullName: "refs/remotes/origin/other", kind: .remote, object: commit, commit: commit),
                GitRef(fullName: "refs/tags/v1", kind: .tag, object: commit, commit: commit),
            ], format: .sha1, revision: 1)
        let labels = GraphRowCache.labels(for: refs)[commit] ?? []
        #expect(labels.map(\.text) == ["main", "aaa", "origin/other", "v1"])
        #expect(labels.first?.kind == .localWithUpstream(remote: "origin", isCurrent: true))
    }

    @MainActor @Test func detachedHeadPill() {
        let commit = testObjectID("c")
        let refs = RefSnapshot(head: .detached(commit: commit), refs: [], format: .sha1, revision: 2)
        #expect(GraphRowCache.labels(for: refs)[commit]?.first?.kind == .detachedHead)
    }
}

@Suite struct MessageReflowTests {
    @Test func joinsHardWrappedParagraphsKeepsStructure() {
        let body =
            "Some of the tests create\nmany refs and then\nverify them.\n\n* topic:\n  t5551: use reftables\n- item one\n\nSigned-off-by: A <a@b>\nAcked-by: B <b@c>"
        #expect(
            MessageReflow.reflow(body)
                == "Some of the tests create many refs and then verify them.\n\n* topic:\n  t5551: use reftables\n- item one\n\nSigned-off-by: A <a@b>\nAcked-by: B <b@c>"
        )
    }
}

@Suite struct DisplayTextMoreTests {
    @Test func keepNewlinesAndC1() {
        #expect(DisplayText.sanitize("a\nb", keepNewlines: true) == "a\nb")
        #expect(DisplayText.sanitize("a\nb") == "a\u{240A}b")
        #expect(DisplayText.sanitize("x\u{9B}y") == "x\u{FFFD}y")
    }
}

@Suite struct GraphVisualStyleTests {
    let mid: CGFloat = 16
    let height: CGFloat = 32

    @Test func fullSegmentIsVertical() {
        let box = GraphEdgeGeometry.path(x0: 20, x1: 20, half: .full, mid: mid, height: height).boundingBoxOfPath
        #expect(box.minX == 20 && box.maxX == 20 && box.minY == 0 && box.maxY == height)
    }

    @Test func topElbowRunsDownThenHorizontallyIntoTheNode() {
        let path = GraphEdgeGeometry.path(x0: 68, x1: 20, half: .top, mid: mid, height: height)
        #expect(path.currentPoint == CGPoint(x: 20, y: mid))
        let box = path.boundingBoxOfPath
        #expect(box.minY >= -0.001 && box.maxY <= mid + 0.001)
        #expect(box.minX >= 20 - 0.001 && box.maxX <= 68 + 0.001)
        // Still on the source lane just above the turn.
        #expect(path.contains(CGPoint(x: 68, y: 1), using: .winding) == false)
        #expect(stroked(path).contains(CGPoint(x: 68, y: 1)))
        #expect(stroked(path).contains(CGPoint(x: 30, y: mid)))
    }

    @Test func bottomElbowLeavesTheNodeHorizontallyThenRunsDown() {
        let path = GraphEdgeGeometry.path(x0: 20, x1: 44, half: .bottom, mid: mid, height: height)
        #expect(path.currentPoint == CGPoint(x: 44, y: height))
        let box = path.boundingBoxOfPath
        #expect(box.minY >= mid - 0.001 && box.maxY <= height + 0.001)
        #expect(stroked(path).contains(CGPoint(x: 22, y: mid)))
        #expect(stroked(path).contains(CGPoint(x: 44, y: height - 1)))
    }

    @Test func narrowLaneChangeUsesTheLaneGapAsRadius() {
        // |dx| < half row: the turn radius shrinks so the path never overshoots either lane.
        let path = GraphEdgeGeometry.path(x0: 20, x1: 26, half: .bottom, mid: mid, height: height)
        let box = path.boundingBoxOfPath
        #expect(box.minX >= 20 - 0.001 && box.maxX <= 26 + 0.001)
    }

    private func stroked(_ path: CGPath) -> CGPath {
        path.copy(strokingWithWidth: 2, lineCap: .butt, lineJoin: .round, miterLimit: 1)
    }

    @Test func metricsFitAvatarNodes() {
        for metrics in [GraphMetrics.compact, .comfortable] {
            #expect(metrics.nodeDiameter < metrics.rowHeight)
            #expect(metrics.laneSpacing >= metrics.nodeDiameter)
            #expect(metrics.mergeDotDiameter < metrics.nodeDiameter)
            #expect(metrics.pillHeight < metrics.rowHeight)
        }
    }

    @MainActor @Test func avatarCacheReusesImagesUntilAppearanceChanges() throws {
        let style = GraphStyle(density: .comfortable)
        _ = style.update(appearance: try #require(NSAppearance(named: .aqua)))
        let key = GraphStyle.AvatarKey(initials: "AR", authorSlot: 3, laneSlot: 1, diameter: 22, ring: 2, scale: 2)
        let first = try #require(style.avatar(key))
        #expect(first.width == 44 && first.height == 44)
        #expect(style.avatar(key) === first)
        #expect(style.cachedAvatarCount == 1)
        _ = style.update(appearance: try #require(NSAppearance(named: .darkAqua)))
        #expect(style.cachedAvatarCount == 0)
        #expect(style.avatar(key) !== first)
    }

    @MainActor @Test func refColumnDrawsFirstLabelAndOverflow() throws {
        let style = GraphStyle(density: .comfortable)
        _ = style.update(appearance: try #require(NSAppearance(named: .aqua)))
        let cell = RefsCellView(frame: NSRect(x: 0, y: 0, width: 150, height: 32))
        cell.style = style
        let main = RefLabel(kind: .current, text: "main", fullName: "refs/heads/main")
        let tag = RefLabel(kind: .tag, text: "v1", fullName: "refs/tags/v1")
        cell.content = .init(labels: [main, tag], labelColor: 0)
        let image = try #require(cell.bitmapImageRepForCachingDisplay(in: cell.bounds))
        cell.cacheDisplay(in: cell.bounds, to: image)
        #expect(cell.pillFrames.count == 2)
        let firstFrame = cell.pillFrames[0].1
        #expect(cell.label(at: NSPoint(x: firstFrame.midX, y: firstFrame.midY))?.label == main)
        let overflowFrame = cell.pillFrames[1].1
        #expect(cell.label(at: NSPoint(x: overflowFrame.midX, y: overflowFrame.midY))?.isOverflow == true)
        #expect(overflowFrame.maxX <= cell.bounds.width)
    }

    @MainActor @Test func longBranchNameTruncatesInsideTheColumn() throws {
        let style = GraphStyle(density: .compact)
        _ = style.update(appearance: try #require(NSAppearance(named: .darkAqua)))
        let cell = RefsCellView(frame: NSRect(x: 0, y: 0, width: 90, height: 26))
        cell.style = style
        let long = RefLabel(kind: .local, text: String(repeating: "feature/very-long-name-", count: 4), fullName: "x")
        cell.content = .init(labels: [long, long, long], labelColor: 2)
        let image = try #require(cell.bitmapImageRepForCachingDisplay(in: cell.bounds))
        cell.cacheDisplay(in: cell.bounds, to: image)
        #expect(cell.pillFrames.allSatisfy { $0.1.maxX <= cell.bounds.width })
    }
}
