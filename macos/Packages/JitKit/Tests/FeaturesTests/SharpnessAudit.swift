import AppKit
import DesignSystem

@testable import Features

/// Finds drawn layers the window server has to resample, which is what a blurred label or icon is.
///
/// A layer with contents holds a bitmap drawn at `contentsScale` pixels per point. It is sharp only when that
/// equals the device pixels one of its points covers on screen (every enclosing transform included).
@MainActor
enum SharpnessAudit {
    struct SoftLayer: CustomStringConvertible {
        let kind: String
        /// Pixels per point the bitmap was drawn with, and pixels per point it covers on screen.
        let drawn, shown: CGFloat
        /// In window points from the top left.
        let rect: NSRect
        let owner: String

        var description: String {
            "\(kind) drawn at \((drawn * 1000).rounded() / 1000)×, shown at \((shown * 1000).rounded() / 1000)× "
                + "at \(rect.integral) in \(owner)"
        }
    }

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
            // A nine-part image is stretched on purpose (shadows, scroller tracks).
            layer.contentsCenter == CGRect(x: 0, y: 0, width: 1, height: 1), let top = root.layer
        else { return nil }
        let unit = layer.convert(CGRect(x: 0, y: 0, width: 1, height: 1), to: top)
        let shown = unit.height * window.backingScaleFactor
        guard abs(shown - layer.contentsScale) > 0.005 * shown else { return nil }
        var rect = layer.convert(layer.bounds, to: top)
        if !(top.contentsAreFlipped()) { rect.origin.y = root.bounds.height - rect.maxY }
        return SoftLayer(
            kind: String(describing: type(of: layer)), drawn: layer.contentsScale, shown: shown, rect: rect,
            owner: owner)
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
