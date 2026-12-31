import AppKit
import DesignSystem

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
    static let delay: TimeInterval = 0.1
    /// How many times in a row a position is corrected that something puts back.
    static let patience = 3

    private weak var workspace: NSView?
    private let moved = NSHashTable<NSClipView>.weakObjects()
    /// Lists whose rows are checked too: SwiftUI on macOS 26 leaves some where the previous zoom put them.
    private let tables = NSHashTable<NSTableView>.weakObjects()
    /// The last correction of each view.
    private let corrections = NSMapTable<NSClipView, Correction>.weakToStrongObjects()
    /// How many times a position was corrected (tests).
    private(set) var alignments = 0

    private final class Correction {
        let from: NSPoint
        let to: NSPoint
        /// How many times in a row this was corrected.
        let count: Int
        /// Made for the zoom and the display shown now.
        var isCurrent = true

        init(from: NSPoint, to: NSPoint, count: Int) {
            self.from = from
            self.to = to
            self.count = count
        }
    }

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
        for case let correction as Correction in corrections.objectEnumerator() ?? NSEnumerator() {
            correction.isCurrent = false
        }
        func visit(_ view: NSView) {
            if let clip = view as? NSClipView, clip.superview !== workspace { moved.add(clip) }
            if let table = view as? NSTableView { tables.add(table) }
            view.subviews.forEach(visit)
        }
        workspace?.subviews.forEach(visit)
        schedule()
    }

    /// The main run loop makes the delayed call. A sleeping task wakes on the shared pool of threads instead, and lists
    /// stayed blurred for as long as background work kept all of those busy.
    private func schedule() {
        Self.cancelPreviousPerformRequests(withTarget: self, selector: #selector(alignMoved), object: nil)
        perform(#selector(alignMoved), with: nil, afterDelay: Self.delay, inModes: [.common])
    }

    @objc private func alignMoved() {
        let clips = moved.allObjects
        moved.removeAllObjects()
        for table in tables.allObjects { table.enumerateAvailableRowViews { row, _ in row.alignToPixels() } }
        tables.removeAllObjects()
        for clip in clips {
            let position = clip.bounds.origin
            let last = corrections.object(forKey: clip)
            // The system may put a list back once, as when the window changes. But the two must not take turns forever.
            let repeats = last.flatMap { $0.isCurrent && Self.isSame($0.from, position) ? $0.count : nil } ?? 0
            guard repeats < Self.patience else { continue }
            // Without the last correction, or they would add up: the same list then stood a pixel lower after
            // zooming in to a level than after zooming out to it.
            let standing = last.flatMap { Self.isSame($0.to, position) ? $0 : nil }
            let start = standing?.from ?? position
            guard let target = Self.aligned(start, of: clip) else { continue }
            guard !Self.isSame(target, position) else {
                standing?.isCurrent = true
                continue
            }
            clip.scroll(to: target)
            (clip.superview as? NSScrollView)?.reflectScrolledClipView(clip)
            alignments += 1
            corrections.setObject(Correction(from: start, to: target, count: repeats + 1), forKey: clip)
        }
    }

    private static func isSame(_ one: NSPoint, _ other: NSPoint) -> Bool {
        abs(one.x - other.x) + abs(one.y - other.y) < 0.0001
    }

    /// The scroll position nearest to `position` that puts the content's origin on a whole pixel.
    private static func aligned(_ position: NSPoint, of clip: NSClipView) -> NSPoint? {
        guard let window = clip.window, let document = clip.documentView, clip.superview is NSScrollView
        else { return nil }
        let scale = window.backingScaleFactor
        let origin = document.convert(document.bounds.origin, to: nil)
        let zero = clip.convert(NSPoint.zero, to: nil)
        let offset = clip.convert(
            NSPoint(x: clip.bounds.origin.x - position.x, y: clip.bounds.origin.y - position.y), to: nil)
        func missing(_ value: CGFloat) -> CGFloat {
            let pixels = value * scale
            // Conversions carry rounding noise, and a hundredth of a pixel shows nothing.
            let shift = (pixels + PixelGrid.tieBreak).rounded() - pixels
            return abs(shift) > 0.01 ? shift / scale : 0
        }
        // Where the content would be at `position`, in the window.
        let shift = NSPoint(
            x: missing(origin.x + offset.x - zero.x), y: missing(origin.y + offset.y - zero.y))
        let start = clip.convert(NSPoint.zero, from: nil)
        let moved = clip.convert(shift, from: nil)
        return NSPoint(x: position.x - (moved.x - start.x), y: position.y - (moved.y - start.y))
    }
}
