import AppKit
import DesignSystem
import Services
import SwiftUI
import Testing

@testable import Features

@MainActor @Suite(.serialized) struct ZoomTypographyTests {
    private struct FontProbe: View {
        let report: (CGFloat) -> Void
        @Environment(\.font) private var font
        @Environment(\.fontResolutionContext) private var context

        var body: some View {
            let pointSize = (font ?? TypeToken.body.font).resolve(in: context).pointSize
            Text("Sharp text 0123")
                .onChange(of: pointSize, initial: true) { _, value in report(value) }
        }
    }

    @Test func textSymbolsAndNestedStylesRenderAtTheDestinationFontSize() async throws {
        _ = NSApplication.shared
        var bodySize: CGFloat = 0
        var symbolSize: CGFloat = 0
        var nestedSize: CGFloat = 0
        let host = WorkspaceHostingView(
            rootView: VStack(alignment: .leading) {
                FontProbe { bodySize = $0 }.typeStyle(.body)
                FontProbe { symbolSize = $0 }.symbolSize(IconSize.md)
                FontProbe { nestedSize = $0 }.typeStyle(.caption).scaledFont(TypeToken.title.font)
            })
        host.sizingOptions = []
        host.frame = NSRect(x: 20, y: 400, width: 400, height: 100)
        let canvas = NSView(frame: NSRect(x: 0, y: 0, width: 960, height: 600))
        canvas.addSubview(host)
        let viewport = WorkspaceZoomView()
        viewport.documentView = canvas
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = viewport
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        for level in PreferencesStore.ZoomLevel.allCases {
            let scale = CGFloat(level.factor)
            viewport.setZoom(scale)
            window.layoutIfNeeded()
            viewport.layoutSubtreeIfNeeded()
            // The platform font resolver rounds fractional sizes to quarter points.
            #expect(
                await ClosedTabDeallocatesTests.waitUntil {
                    abs(bodySize - TypeToken.body.size * scale) < 0.13
                        && abs(symbolSize - IconSize.md * scale) < 0.13
                        && abs(nestedSize - TypeToken.caption.size * scale) < 0.13
                }, "Native glyph sizes must follow zoom \(scale): \(bodySize), \(symbolSize), \(nestedSize)")
        }
    }

    @Test func multilineTextKeepsItsFirstBaselineWithEnlargedGlyphs() async throws {
        _ = NSApplication.shared
        var bodyHeight: CGFloat = 0
        var titleY: CGFloat = -1
        let host = WorkspaceHostingView(
            rootView: HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Several lines of text must wrap without moving the title to the last line.")
                    .typeStyle(.body)
                    .frame(width: 100)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: {
                        bodyHeight = $0
                    }
                Text("Title").typeStyle(.title)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.frame(in: .named("baselines")).minY
                    } action: {
                        titleY = $0
                    }
            }.coordinateSpace(name: "baselines").environment(\.workspaceZoomFactor, 1.5))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 160)
        _ = Snapshot.render(host, size: NSSize(width: 300, height: 160), variant: .light)
        #expect(await ClosedTabDeallocatesTests.waitUntil { bodyHeight > 40 && titleY >= 0 })
        // Losing the custom layout's first baseline would align the title to the paragraph's bottom.
        #expect(titleY < 10)
    }

    /// SwiftUI sometimes gives a text field the height of the last zoom's font (`FieldRenewal`). The commit
    /// description was 12 points higher at 100 % after 125 %, and everything above it had moved up.
    @Test func fieldsHaveTheHeightOfTheirFontAfterEveryZoom() async throws {
        let world = try await CommitComposerTests().world()
        let models = (0..<2).map { _ in
            CommitComposerModel(
                session: world.session, profiles: world.profiles, drafts: CommitDrafts(location: world.location))
        }
        // It is rare: many fields give a zoom many chances, and still only some runs would show it.
        // `FieldRenewalTests` has the rule itself.
        let host = WorkspaceHostingView(
            rootView: Grid {
                ForEach(0..<2) { _ in GridRow { ForEach(0..<8) { CommitComposerView(model: models[$0 % 2]) } } }
            })
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 2400, height: 1200)
        let canvas = NSView(frame: NSRect(x: 0, y: 0, width: 2400, height: 1200))
        canvas.addSubview(host)
        let viewport = WorkspaceZoomView()
        viewport.documentView = canvas
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = viewport
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        // Not earlier: a composer that appears takes its draft.
        models[1].details = (1...6).map { "Line \($0)" }.joined(separator: "\n")
        func fields(in view: NSView) -> [NSTextField] {
            view.subviews.flatMap { ($0 as? NSTextField).map { [$0] } ?? fields(in: $0) }
        }
        func heights() -> [CGFloat] {
            fields(in: host)
                .map { $0.convert($0.bounds, to: nil).height.rounded() }
        }
        /// Of a summary, an empty description, a summary and a description of six lines.
        func expected(_ zoom: CGFloat) -> [CGFloat] {
            let summary = NSFont.systemFont(ofSize: TypeToken.headline.size * zoom, weight: .semibold)
            let details = NSFont.systemFont(ofSize: TypeToken.body.size * zoom)
            let layout = NSLayoutManager()
            let text = NSAttributedString(string: models[1].details, attributes: [.font: details])
            return [
                layout.defaultLineHeight(for: summary), layout.defaultLineHeight(for: details) * 4,
                layout.defaultLineHeight(for: summary),
                text.boundingRect(with: host.bounds.size, options: .usesLineFragmentOrigin).height,
            ]
        }
        var wrong: [String: Int] = [:]
        var last: CGFloat = 1
        for step in 0..<80 {
            let levels = PreferencesStore.ZoomLevel.allCases.map { CGFloat($0.factor) }.filter { $0 != last }
            let zoom = levels[(step * 7919 + step / 5) % levels.count]
            viewport.setZoom(zoom)
            let expected = expected(zoom)
            // A field that is measured again has its height a frame later.
            for _ in 0..<20 {
                try await Task.sleep(for: .milliseconds(4))
                if zip(heights().indices, heights()).allSatisfy({ $1 == expected[$0 % 4] }) { break }
            }
            let heights = heights()
            #expect(heights.count == 32)
            for (index, height) in heights.enumerated() where height != expected[index % 4] {
                wrong["\(last) -> \(zoom): \(height) not \(expected[index % 4])", default: 0] += 1
            }
            last = zoom
        }
        #expect(wrong.isEmpty)
    }
}
