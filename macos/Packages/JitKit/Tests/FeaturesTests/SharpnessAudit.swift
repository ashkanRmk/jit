import AppKit
import DesignSystem

@testable import Features

/// Finds drawn layers the window server has to resample, which is what a blurred label or icon is.
///
/// A layer with contents holds a bitmap drawn at `contentsScale` pixels per point. It is sharp only when that
/// equals the device pixels one of its points covers on screen (every enclosing transform included), and when the
/// bitmap starts on a whole device pixel. Both are needed: a bitmap of the right size half a pixel off is as
/// blurred as one of the wrong size. What a view draws *inside* its bitmap is for the view's own tests
/// (`GraphSharpnessTests`).
@MainActor
enum SharpnessAudit {
    struct SoftLayer: CustomStringConvertible {
        let kind: String
        /// Pixels per point the bitmap was drawn with, and pixels per point it covers on screen.
        let drawn, shown: CGFloat
        /// Distance from the bitmap's corner to the nearest whole device pixel, across and down.
        let off: CGSize
        /// In window points from the top left.
        let rect: NSRect
        let owner: String

        var description: String {
            "\(kind) drawn at \((drawn * 1000).rounded() / 1000)×, shown at \((shown * 1000).rounded() / 1000)×, "
                + "\((off.width * 1000).rounded() / 1000) and \((off.height * 1000).rounded() / 1000) px off the grid, "
                + "at \(rect.integral) in \(owner)"
        }
    }

    /// How many pixels off the grid nobody can see: one twentieth of the next pixel is mixed in then. macOS 26 once left
    /// a graph 0.03 off by rounding, and what looked blurred was a tenth to a half.
    private static let tolerance: CGFloat = 0.05

    /// AppKit labels that show an ellipsis although their row has room for the whole text.
    static func needlesslyCutLabels(in window: NSWindow) -> [String] {
        var found: [String] = []
        func visit(_ view: NSView) {
            guard !view.isHiddenOrHasHiddenAncestor else { return }
            if let label = view as? PixelAlignedLabel, let cell = label.cell as? NSTextFieldCell {
                let missing = cell.cellSize.width - label.bounds.width
                // More than a few points is a text that really is too long for its row.
                if missing > 0.001, missing < 4 { found.append("“\(label.stringValue)” lacks \(missing) pt") }
            }
            view.subviews.forEach(visit)
        }
        if let content = window.contentView { visit(content) }
        return found
    }

    /// What the side panels ask the window server to blend with their glass: vibrant system text, symbols and fields.
    ///
    /// Under the workspace zoom that fails at some window sizes: the same label was twice as bright, and a system
    /// search field black, at 90 % and 110 %. Panels use colors that need no blending.
    static func blendedLayers(in window: NSWindow) -> [String] {
        var found: [String] = []
        func visit(_ layer: CALayer, owner: String) {
            guard !layer.isHidden, layer.opacity > 0 else { return }
            let owner = (layer.delegate as? NSView).map { String(describing: type(of: $0)) } ?? owner
            if let filter = layer.compositingFilter.map({ "\($0)" }),
                filter.hasPrefix("plus") || filter.hasPrefix("vibrant")
            {
                found.append("\(filter) in \(owner.prefix(60)) at \(layer.convert(layer.bounds, to: nil).integral)")
            }
            for child in layer.sublayers ?? [] { visit(child, owner: owner) }
        }
        /// Fields the system may blend: macOS 26 does it only in some states of the window, macOS 27 never.
        func visit(_ view: NSView) {
            guard !view.isHidden else { return }
            if view is NSTextField, !(view is PixelAlignedLabel), view.effectiveAppearance.allowsVibrancy {
                found.append("\(type(of: view)) with \(view.effectiveAppearance.name.rawValue)")
            }
            view.subviews.forEach(visit)
        }
        func panels(_ controller: NSViewController?) -> [NSView] {
            guard let controller else { return [] }
            if let split = controller as? NSSplitViewController {
                return split.splitViewItems.filter { $0.behavior != .default }.map(\.viewController.view)
            }
            return controller.children.flatMap(panels)
        }
        for panel in panels(window.contentViewController) where !panel.isHiddenOrHasHiddenAncestor {
            if let layer = panel.layer { visit(layer, owner: "panel") }
            visit(panel)
        }
        return found
    }

    /// Every layer the window server has to resample, and how many it could look at.
    static func softLayers(in window: NSWindow) -> (soft: [SoftLayer], drawn: Int) {
        guard let root = window.contentView?.superview ?? window.contentView, let layer = root.layer else {
            return ([], 0)
        }
        var found: [SoftLayer] = []
        var drawn = 0
        func visit(_ layer: CALayer, owner: String) {
            guard !layer.isHidden, layer.opacity > 0 else { return }
            var owner = owner
            if let view = layer.delegate as? NSView {
                if view.isHidden { return }
                let name = String(describing: type(of: view))
                if !name.hasPrefix("NS"), !name.hasPrefix("_") { owner = String(name.prefix(60)) }
            }
            if layer.contents != nil, layer.bounds.width > 0, layer.bounds.height > 0 { drawn += 1 }
            if let soft = softness(of: layer, in: root, window: window, owner: owner) { found.append(soft) }
            for child in layer.sublayers ?? [] { visit(child, owner: owner) }
        }
        visit(layer, owner: "window")
        return (found, drawn)
    }

    private static func softness(of layer: CALayer, in root: NSView, window: NSWindow, owner: String) -> SoftLayer? {
        guard layer.contents != nil, layer.bounds.width > 0, layer.bounds.height > 0,
            // The outline of a system glass panel: a shape evaluated for each pixel, not a bitmap (macOS 26).
            String(describing: type(of: layer)) != "CASDFElementLayer",
            // A nine-part image is stretched on purpose (shadows, scroller tracks).
            layer.contentsCenter == CGRect(x: 0, y: 0, width: 1, height: 1), let top = root.layer
        else { return nil }
        let unit = layer.convert(CGRect(x: 0, y: 0, width: 1, height: 1), to: top)
        let shown = unit.height * window.backingScaleFactor
        // How far the bitmap's corner is from a whole device pixel.
        let corner = layer.convert(layer.bounds.origin, to: top)
        func between(_ value: CGFloat) -> CGFloat {
            let pixels = value * window.backingScaleFactor
            return abs(pixels - pixels.rounded())
        }
        let atRealSize = abs(shown - window.backingScaleFactor) < 0.005
        let off =
            isSystemPlaced(layer, atRealSize: atRealSize)
            ? CGSize.zero : CGSize(width: between(corner.x), height: between(corner.y))
        guard abs(shown - layer.contentsScale) > 0.005 * shown || max(off.width, off.height) > tolerance else {
            return nil
        }
        var rect = layer.convert(layer.bounds, to: top)
        if !(top.contentsAreFlipped()) { rect.origin.y = root.bounds.height - rect.maxY }
        return SoftLayer(
            kind: String(describing: type(of: layer)), drawn: layer.contentsScale, shown: shown, off: off,
            rect: rect, owner: owner)
    }

    /// Positions that are the system's own at any zoom: the icon in a search field that isn't magnified, and the plain
    /// square between two scrollers.
    private static func isSystemPlaced(_ layer: CALayer, atRealSize: Bool) -> Bool {
        var view = layer.delegate as? NSView
        if let view, view.superview is NSScrollView, !(view is NSClipView) { return true }
        while let current = view {
            if current is NSSearchField { return atRealSize }
            if String(describing: type(of: current)) == "NSToolbarItemViewer" { return true }
            view = current.superview
        }
        return false
    }

    /// Scrolls every list and code view by a fraction of a point, as a trackpad does.
    static func scrollABit(in window: NSWindow) { scroll(in: window) { bounds, _ in bounds.origin.y += 7.3 } }

    static func scrollToEnd(in window: NSWindow) {
        scroll(in: window) { bounds, document in bounds.origin.y = document.maxY - bounds.height + 0.3 }
    }

    private static func scroll(in window: NSWindow, _ change: (inout NSRect, NSRect) -> Void) {
        func visit(_ view: NSView) {
            if let scroll = view as? NSScrollView, !(scroll is WorkspaceZoomView), let document = scroll.documentView,
                document.frame.height > scroll.contentView.bounds.height + 20
            {
                let clip = scroll.contentView
                var bounds = clip.bounds
                change(&bounds, document.frame)
                clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
                scroll.reflectScrolledClipView(clip)
            }
            view.subviews.forEach(visit)
        }
        if let content = window.contentView { visit(content) }
    }

    /// Writes the window as PNG with every soft layer outlined (`JIT_UI_EVIDENCE_DIR`).
    static func writeEvidence(_ soft: [SoftLayer], of window: NSWindow, name: String) {
        guard let directory = ProcessInfo.processInfo.environment["JIT_UI_EVIDENCE_DIR"],
            let view = window.contentView?.superview ?? window.contentView,
            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.red.setStroke()
        for item in soft {
            NSBezierPath(
                rect: NSRect(
                    x: item.rect.minX, y: view.bounds.height - item.rect.maxY, width: item.rect.width,
                    height: item.rect.height)
            ).stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try? rep.representation(using: .png, properties: [:])?.write(
            to: URL(fileURLWithPath: directory + "/" + name + ".png"))
    }
}
