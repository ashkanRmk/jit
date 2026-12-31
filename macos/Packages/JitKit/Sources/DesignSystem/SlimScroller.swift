import AppKit

public enum ScrollBarMetrics {
    /// The room a scroll bar takes beside the content. The system's takes 17 points.
    public static let width: CGFloat = 10
    /// The thickness of the part that moves.
    public static let knob: CGFloat = 6
}

/// A narrow scroll bar for when scroll bars are always shown (a mouse is attached, or the system setting says so).
///
/// Position, dragging and clicks in the track are the system's. The bars that float over the content while it
/// scrolls stay the system's altogether: they are narrow already.
public final class SlimScroller: NSScroller {
    public override class var isCompatibleWithOverlayScrollers: Bool { true }

    public override class func scrollerWidth(
        for controlSize: NSControl.ControlSize, scrollerStyle: NSScroller.Style
    ) -> CGFloat {
        guard scrollerStyle == .legacy else {
            return super.scrollerWidth(for: controlSize, scrollerStyle: scrollerStyle)
        }
        return ScrollBarMetrics.width
    }

    private var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard !trackingAreas.contains(where: { $0.owner === self && $0.userInfo?["slim"] != nil }) else { return }
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self,
                userInfo: ["slim": true]))
    }

    public override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
    }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    /// The system measures its parts for its own thickness. Here each takes the bar's whole width, so that the bar
    /// can be grabbed anywhere.
    public override func rect(for partCode: NSScroller.Part) -> NSRect {
        var part = super.rect(for: partCode)
        guard scrollerStyle == .legacy, !part.isEmpty else { return part }
        if bounds.height > bounds.width {
            part.origin.x = bounds.minX
            part.size.width = bounds.width
        } else {
            part.origin.y = bounds.minY
            part.size.height = bounds.height
        }
        return part
    }

    /// The track has no surface of its own: the bar stands on the list's background.
    public override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        if scrollerStyle != .legacy { super.drawKnobSlot(in: slotRect, highlight: flag) }
    }

    public override func drawKnob() {
        guard scrollerStyle == .legacy else { return super.drawKnob() }
        let isVertical = bounds.height > bounds.width
        let part = rect(for: .knob)
        let thickness = min(ScrollBarMetrics.knob, isVertical ? bounds.width : bounds.height)
        let knob = pixelAligned(
            isVertical
                ? NSRect(x: bounds.midX - thickness / 2, y: part.minY, width: thickness, height: part.height)
                : NSRect(x: part.minX, y: bounds.midY - thickness / 2, width: part.width, height: thickness))
        (isHovered ? ColorToken.textSecondary : ColorToken.textTertiary).nsColor.setFill()
        let radius = min(knob.width, knob.height) / 2
        NSBezierPath(roundedRect: knob, xRadius: radius, yRadius: radius).fill()
    }
}

/// Gives every list and text in the app narrow scroll bars, AppKit's and SwiftUI's alike.
///
/// SwiftUI has no way to choose the scroll bar of a `List` or `ScrollView`, so one observer replaces the system's
/// bars where a scroll view gets its first size, before it is drawn. A new list needs nothing.
@MainActor
public final class SlimScrollBars: NSObject {
    private static var shared: SlimScrollBars?

    /// Starts replacing scroll bars. Calling it again does nothing.
    public static func install() {
        guard shared == nil else { return }
        shared = SlimScrollBars()
    }

    private override init() {
        super.init()
        // The first size arrives as a new frame; SwiftUI may add a bar later, when there is something to scroll.
        for name in [NSView.frameDidChangeNotification, NSView.boundsDidChangeNotification] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(clipDidChange(_:)), name: name, object: nil)
        }
    }

    @objc private func clipDidChange(_ notification: Notification) {
        guard let clip = notification.object as? NSClipView, let scroll = clip.superview as? NSScrollView else {
            return
        }
        Self.apply(to: scroll)
    }

    /// Replaces the bars `scroll` has. Bars of a class of their own are left alone.
    public static func apply(to scroll: NSScrollView) {
        func slim(_ scroller: NSScroller?) -> SlimScroller? {
            guard let scroller, type(of: scroller) == NSScroller.self else { return nil }
            let slim = SlimScroller(frame: scroller.frame)
            slim.scrollerStyle = scroller.scrollerStyle
            return slim
        }
        if let vertical = slim(scroll.verticalScroller) { scroll.verticalScroller = vertical }
        if let horizontal = slim(scroll.horizontalScroller) { scroll.horizontalScroller = horizontal }
    }
}
