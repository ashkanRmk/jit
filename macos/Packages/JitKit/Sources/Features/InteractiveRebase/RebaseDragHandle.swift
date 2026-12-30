import AppKit
import DesignSystem
import SwiftUI

/// An explicit native drag source avoids gesture arbitration between the row's selection tap, its
/// controls and SwiftUI's drag recognizer. The editor's native host handles destinations.
struct RebaseDragHandle: NSViewRepresentable {
    let model: RebaseEditorModel
    let oid: String
    let position: Int
    var focusList: () -> Void

    func makeNSView(context: Context) -> RebaseDragHandleView { RebaseDragHandleView() }
    func updateNSView(_ view: RebaseDragHandleView, context: Context) {
        view.model = model
        view.oid = oid
        view.focusList = focusList
        view.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: "Reorder commit")?
            .withSymbolConfiguration(.init(pointSize: IconSize.sm, weight: .regular))
        view.setAccessibilityLabel("Drag commit \(position) to reorder; keyboard alternative Option-Command-Up or Down")
        view.setAccessibilityIdentifier("rebase-drag-\(oid)")
        view.toolTip = "Drag to reorder this commit"
    }
}

@MainActor
final class RebaseDragHandleView: NSView, NSDraggingSource {
    /// Drawn here: an image view centres its image between two pixels of the zoomed workspace.
    var image: NSImage? {
        didSet { needsDisplay = true }
    }

    weak var model: RebaseEditorModel?
    var oid = ""
    var focusList: () -> Void = {}
    private var mouseDownEvent: NSEvent?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        guard let image else { return }
        let size = image.size
        let rect = NSRect(
            x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width,
            height: size.height)
        image.tinted(ColorToken.textTertiary.nsColor).draw(in: pixelAligned(rect))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let model else { return }
        model.selection = oid
        focusList()
        mouseDownEvent = event
    }

    override func mouseUp(with event: NSEvent) { mouseDownEvent = nil }

    override func mouseDragged(with event: NSEvent) {
        guard let model, let image, let mouseDownEvent else { return }
        self.mouseDownEvent = nil
        model.draggedCommit = oid
        let item = NSDraggingItem(pasteboardWriter: oid as NSString)
        item.setDraggingFrame(bounds, contents: image)
        // Start only after movement, and retain the initiating mouse-down event for AppKit.
        beginDraggingSession(with: [item], event: mouseDownEvent, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
        -> NSDragOperation
    {
        return context == .withinApplication ? .move : []
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        // A successful destination moves the commit and clears state synchronously.
        if operation.isEmpty, model?.draggedCommit == oid {
            model?.draggedCommit = nil
            model?.dropTarget = nil
        }
    }
}
