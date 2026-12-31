import AppKit
import SwiftUI
import Testing

@testable import DesignSystem

/// A menu among glass buttons looks like one of them, and a click opens it.
@MainActor @Suite(.serialized) struct GlassMenuTests {
    @Test(arguments: [ControlSize.small, .regular, .large, .extraLarge], [1, 1.5] as [CGFloat])
    func symbolsAreAsHighAsTheTextBesideThem(size: ControlSize, zoom: CGFloat) {
        func height(_ view: some View) -> CGFloat {
            NSHostingView(rootView: view.controlSize(size).environment(\.workspaceZoomFactor, zoom)).fittingSize.height
        }
        let text = height(Button("Commit") {}.secondaryGlassButton())
        #expect(text > 0)
        #expect(height(GlassMenu("More") { Button("Item") {} }) == text)
        #expect(
            height(
                Button {
                } label: {
                    ButtonSymbol("xmark")
                }.secondaryGlassButton()) == text)
    }

    private static let opened: Int32 = 42

    /// In the middle, and beside the symbol.
    ///
    /// Each click has a process of its own, which ends as soon as the menu opens. An open menu runs the main run loop
    /// from within, and there is no good way back: left open, all later tests ran inside it, and closing it stopped the
    /// run loop of the test process on macOS 26, which skipped them.
    @Test func aClickOpensTheMenu() async {
        await #expect(processExitsWith: .exitCode(Self.opened)) { try await Self.click(offset: 0) }
        await #expect(processExitsWith: .exitCode(Self.opened)) { try await Self.click(offset: 14) }
    }

    private static func click(offset: CGFloat) async throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: GlassMenu("More") { Button("Only Item") {} }.frame(width: 200, height: 100))
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 200, height: 100), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let observer = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil
        ) { note in
            let titles = (note.object as? NSMenu)?.items.map(\.title)
            if titles == ["Only Item"] { exit(opened) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 100 + offset, y: 50), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)
            window.sendEvent(try #require(event))
        }
        try await Task.sleep(for: .seconds(5))
    }
}
