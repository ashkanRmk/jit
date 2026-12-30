import AppKit

/// Lets every list and code view in the zoomed workspace come to rest on whole device pixels.
///
/// The system rounds a scroll position to the display's pixels at most, not to those of the zoomed workspace. A
/// list then stops between two pixels, and everything in it is resampled (blurred). One observer covers AppKit
/// and SwiftUI scroll views alike, so a new list needs nothing.
///
/// Positions are left alone while they change, or slow scrolling would stick. A single delayed call follows the
/// last change; nothing runs while nothing scrolls.
@MainActor
final class ScrollPixelAligner: NSObject {
    static let delay: Duration = .milliseconds(100)

    private weak var workspace: NSView?
    private let moved = NSHashTable<NSClipView>.weakObjects()
    /// Lists whose rows are checked too: SwiftUI on macOS 26 leaves some where the previous zoom put them.
    private let tables = NSHashTable<NSTableView>.weakObjects()
    private var pending: Task<Void, Never>?
    /// Where each view was when it was last aligned. One that the system puts back there stays there: the two
    /// must not take turns forever.
    private let alignedFrom = NSMapTable<NSClipView, NSValue>.weakToStrongObjects()
    /// How many times a position was corrected (tests).
    private(set) var alignments = 0

    /// - Parameter workspace: the zoomed view; its own scroll position is left alone, like clips elsewhere.
    init(workspace: NSScrollView) {
        self.workspace = workspace
        super.init()
        // The centre forgets the observer when it goes away.
        NotificationCenter.default.addObserver(
            self, selector: #selector(boundsDidChange(_:)), name: NSView.boundsDidChangeNotification, object: nil)
    }

    @objc private func boundsDidChange(_ notification: Notification) {
        if let clip = notification.object as? NSClipView { didMove(clip) }
    }

    private func didMove(_ clip: NSClipView) {
        guard let workspace, clip.superview !== workspace, clip.isDescendant(of: workspace) else { return }
        moved.add(clip)
        schedule()
    }

    /// The zoom or the display changed: every position may be between two pixels now.
    func alignAll() {
        alignedFrom.removeAllObjects()
        func visit(_ view: NSView) {
            if let clip = view as? NSClipView, clip.superview !== workspace { moved.add(clip) }
            if let table = view as? NSTableView { tables.add(table) }
            view.subviews.forEach(visit)
        }
        workspace?.subviews.forEach(visit)
        schedule()
    }

    private func schedule() {
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: Self.delay)
            guard !Task.isCancelled else { return }
            self?.alignMoved()
        }
    }

    private func alignMoved() {
        pending = nil
        let clips = moved.allObjects
        moved.removeAllObjects()
        for table in tables.allObjects { table.enumerateAvailableRowViews { row, _ in row.alignToPixels() } }
        tables.removeAllObjects()
        for clip in clips {
            let position = clip.bounds.origin
            if let last = alignedFrom.object(forKey: clip)?.pointValue,
                abs(last.x - position.x) + abs(last.y - position.y) < 0.0001
            {
                continue
            }
            guard Self.align(clip) else { continue }
            alignments += 1
            alignedFrom.setObject(NSValue(point: position), forKey: clip)
        }
    }

    /// Moves the content by less than a pixel, so that its origin is on one. `false`: it already was.
    private static func align(_ clip: NSClipView) -> Bool {
        guard let window = clip.window, let document = clip.documentView, let scroll = clip.superview as? NSScrollView
        else { return false }
        let scale = window.backingScaleFactor
        let origin = document.convert(document.bounds.origin, to: nil)
        func missing(_ value: CGFloat) -> CGFloat { ((value * scale).rounded() - value * scale) / scale }
        let shift = NSPoint(x: missing(origin.x), y: missing(origin.y))
        // Conversions carry rounding noise, and a hundredth of a pixel shows nothing.
        guard max(abs(shift.x), abs(shift.y)) * scale > 0.01 else { return false }
        let zero = clip.convert(NSPoint.zero, from: nil)
        let moved = clip.convert(shift, from: nil)
        clip.scroll(
            to: NSPoint(
                x: clip.bounds.origin.x - (moved.x - zero.x), y: clip.bounds.origin.y - (moved.y - zero.y)))
        scroll.reflectScrolledClipView(clip)
        return true
    }
}
