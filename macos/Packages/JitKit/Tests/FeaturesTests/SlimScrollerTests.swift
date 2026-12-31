import AppKit
import DesignSystem
import GitTestKit
import SwiftUI
import Testing

@testable import Features

/// Scroll bars that are always shown are narrow, in AppKit's lists and in SwiftUI's.
@MainActor @Suite(.serialized) struct SlimScrollerTests {
    private func window(_ content: NSView) -> NSWindow {
        _ = NSApplication.shared
        SlimScrollBars.install()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = content
        window.orderBack(nil)
        window.layoutIfNeeded()
        return window
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
    }

    @Test func anAppKitScrollViewGetsNarrowBars() throws {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.scrollerStyle = .legacy
        scroll.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 2000, height: 3000))
        let window = window(scroll)
        defer { window.orderOut(nil) }
        let vertical = try #require(scroll.verticalScroller as? SlimScroller)
        #expect(scroll.horizontalScroller is SlimScroller)
        #expect(vertical.frame.width == ScrollBarMetrics.width)
        // The narrow bar's room goes to the content.
        #expect(scroll.contentView.frame.width == 400 - ScrollBarMetrics.width)
        #expect(scroll.contentView.frame.height == 300 - ScrollBarMetrics.width)
        // It can be grabbed across its whole width, and still scrolls.
        #expect(vertical.rect(for: .knob).width == ScrollBarMetrics.width)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 1500))
        scroll.reflectScrolledClipView(scroll.contentView)
        #expect(vertical.doubleValue > 0.4 && vertical.doubleValue < 0.6)
    }

    @Test func aSwiftUIListGetsThem() async throws {
        let window = window(
            NSHostingView(rootView: List(0..<200, id: \.self) { Text("Row \($0)") }.listStyle(.plain)))
        defer { window.orderOut(nil) }
        await SharpnessTests.settled {
            self.scrollViews(in: window.contentView!).contains { $0.verticalScroller is SlimScroller }
        }
        let bars = scrollViews(in: try #require(window.contentView)).compactMap(\.verticalScroller)
        #expect(!bars.isEmpty)
        #expect(bars.allSatisfy { $0 is SlimScroller })
    }

    /// The whole app, zoomed so far that the panes themselves scroll.
    @Test func everyBarInTheWindowIsNarrow() async throws {
        let chrome = WorkspaceChromeTests()
        let (stage, _) = try await chrome.stage(try GitSandbox(), size: NSSize(width: 960, height: 600))
        defer { stage.controller.close() }
        await chrome.zoom(stage, to: .percent150)
        let scrolls = scrollViews(in: try #require(stage.window.contentView))
        #expect(scrolls.count > 3)
        for scroll in scrolls {
            for bar in [scroll.verticalScroller, scroll.horizontalScroller].compactMap({ $0 }) {
                #expect(bar is SlimScroller, "\(type(of: scroll)) has a \(type(of: bar))")
            }
        }
        #expect(stage.viewport.horizontalScroller?.isHidden == false)
        #expect(stage.viewport.horizontalScroller?.frame.height == ScrollBarMetrics.width)
    }
}
