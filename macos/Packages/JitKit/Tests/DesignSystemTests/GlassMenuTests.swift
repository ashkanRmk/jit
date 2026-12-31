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

    /// In the middle, and beside the symbol.
    @Test(arguments: [0, 14] as [CGFloat]) func aClickOpensTheMenu(offset: CGFloat) async throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: GlassMenu("More") { Button("Only Item") {} }.frame(width: 200, height: 100))
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 200, height: 100), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        var titles: [String] = []
        // The menu is closed before it is on the screen.
        let observer = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil
        ) { note in
            nonisolated(unsafe) let object = note.object
            MainActor.assumeIsolated {
                guard let menu = object as? NSMenu else { return }
                titles += menu.items.map(\.title)
                menu.cancelTrackingWithoutAnimation()
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        // Sent, not posted: a posted event ends the run loop of the test process.
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 100 + offset, y: 50), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)
            window.sendEvent(try #require(event))
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(titles.contains("Only Item"), "\(titles)")
    }
}
