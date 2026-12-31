import AppKit
import DesignSystem
import GitTestKit
import Services
import Testing

@testable import Features

/// The sidebar's filter field and its show / hide buttons, driven through the window.
@MainActor @Suite(.serialized) struct SidebarFilterTests {
    private struct Sidebar {
        let stage: SharpnessTests.Stage
        let navigator: NavigatorViewController
        let outline: NavigatorOutlineView

        @MainActor var titles: [String] {
            (0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? NavigatorNode)?.ref?.shortName }
        }

        @MainActor var buttons: [PixelAlignedDisclosureButton] {
            (0..<outline.numberOfRows).compactMap { outline.rowView(atRow: $0, makeIfNecessary: false) }
                .flatMap { $0.subviews.compactMap { $0 as? PixelAlignedDisclosureButton } }
        }
    }

    private func sidebar() async throws -> Sidebar {
        let sandbox = try GitSandbox()
        let repo = try await sandbox.makeRepository()
        try await repo.commit("Commit")
        for name in ["login", "search", "settings"] { try await repo.branch(name) }
        let stage = try SharpnessTests.Stage(sandbox)
        let workbench = try await stage.open(repo)
        let navigator = try #require(workbench.navigator)
        let outline = try #require(WorkspaceChromeTests.first(NavigatorOutlineView.self, in: navigator.view))
        let sidebar = Sidebar(stage: stage, navigator: navigator, outline: outline)
        await SharpnessTests.settled { sidebar.titles.count == 4 }
        return sidebar
    }

    private func editor(_ sidebar: Sidebar) async throws -> NSTextView {
        let window = sidebar.stage.window
        window.makeKeyAndOrderFront(nil)
        sidebar.navigator.focusFilter()
        await SharpnessTests.settled { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
        return try #require(window.firstResponder as? NSTextView)
    }

    @Test func typingFiltersAndEscapeClears() async throws {
        let sidebar = try await sidebar()
        defer { sidebar.stage.controller.close() }
        let editor = try await editor(sidebar)
        #expect(editor.isDescendant(of: sidebar.navigator.view))
        editor.insertText("sea", replacementRange: editor.selectedRange())
        await SharpnessTests.settled { sidebar.titles == ["search"] }
        #expect(sidebar.titles == ["search"])
        let escape = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: sidebar.stage.window.windowNumber, context: nil, characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        sidebar.stage.window.sendEvent(escape)
        await SharpnessTests.settled { sidebar.titles.count == 4 }
        #expect(sidebar.titles.count == 4)
        // The next one leaves the field.
        sidebar.stage.window.sendEvent(escape)
        await SharpnessTests.settled { (sidebar.stage.window.firstResponder as? NSTextView)?.isFieldEditor != true }
    }

    /// The app has one keyboard focus. In a full run with tests side by side, a snapshot of the command palette, which
    /// focuses its own field, takes it away from the test below.
    private nonisolated static var hasFocusToItself: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["JIT_FULL_SUITE"] == nil || environment["JIT_TEST_SERIAL"] == "1"
    }

    /// Zooming does not take the field away from someone who types.
    @Test(.enabled(if: hasFocusToItself, "another test can take the keyboard focus"))
    func typingGoesOnThroughAZoom() async throws {
        let sidebar = try await sidebar()
        defer { sidebar.stage.controller.close() }
        let window = sidebar.stage.window
        let editor = try await editor(sidebar)
        editor.insertText("se", replacementRange: editor.selectedRange())
        for level in [PreferencesStore.ZoomLevel.percent125, .percent80, .percent100] {
            await WorkspaceChromeTests().zoom(sidebar.stage, to: level)
            #expect((window.firstResponder as? NSTextView)?.string == "se", "at \(level)")
        }
        let still = try #require(window.firstResponder as? NSTextView)
        still.insertText("a", replacementRange: still.selectedRange())
        await SharpnessTests.settled { sidebar.titles == ["search"] }
        #expect(sidebar.titles == ["search"])
    }

    @Test func revealingABranchClearsTheFilter() async throws {
        let sidebar = try await sidebar()
        defer { sidebar.stage.controller.close() }
        let editor = try await editor(sidebar)
        editor.insertText("sea", replacementRange: editor.selectedRange())
        await SharpnessTests.settled { sidebar.titles == ["search"] }
        sidebar.navigator.reveal(fullName: "refs/heads/login")
        await SharpnessTests.settled { sidebar.titles.count == 4 }
        #expect(sidebar.titles.count == 4)
        let selected = sidebar.outline.item(atRow: sidebar.outline.selectedRow) as? NavigatorNode
        #expect(selected?.ref?.shortName == "login")
    }

    @Test func aSectionsButtonHidesAndShowsItsRows() async throws {
        let sidebar = try await sidebar()
        defer { sidebar.stage.controller.close() }
        await SharpnessTests.settled { !sidebar.buttons.isEmpty }
        let button = try #require(sidebar.buttons.first)
        #expect(button.state == .on)
        #expect(button.accessibilityLabel() == "Hide")
        func pointsDown() -> Bool { button.symbolImage.map { $0.size.width > $0.size.height } ?? false }
        #expect(pointsDown())
        // Not `performClick`: it posts an event, which stops the run loop the tests run in.
        func click() { button.sendAction(button.action, to: button.target) }
        click()
        await SharpnessTests.settled { sidebar.titles.isEmpty }
        #expect(sidebar.titles.isEmpty)
        #expect(button.state == .off)
        #expect(button.accessibilityLabel() == "Show")
        #expect(!pointsDown())
        click()
        await SharpnessTests.settled { sidebar.titles.count == 4 }
        #expect(sidebar.titles.count == 4)
        #expect(button.state == .on)
    }

    /// Rows color themselves: readable against the sidebar, and white on the accent-colored selection.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func rowsStayReadable(_ appearance: NSAppearance.Name) async throws {
        let sidebar = try await sidebar()
        defer { sidebar.stage.controller.close() }
        sidebar.stage.window.appearance = NSAppearance(named: appearance)
        func brightness(_ color: NSColor?, in view: NSView) -> CGFloat {
            var result: CGFloat = -1
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                guard let color = color?.usingColorSpace(.sRGB) else { return }
                let grey = 0.299 * color.redComponent + 0.587 * color.greenComponent + 0.114 * color.blueComponent
                // What a color with some transparency looks like on the sidebar.
                let back: CGFloat = appearance == .aqua ? 0.93 : 0.15
                result = grey * color.alphaComponent + back * (1 - color.alphaComponent)
            }
            return result
        }
        func labels(_ row: Int) -> [NSTextField] {
            sidebar.outline.view(atColumn: 0, row: row, makeIfNecessary: true)?.subviews
                .compactMap { $0 as? NSTextField }.filter { !$0.stringValue.isEmpty && !$0.isHidden } ?? []
        }
        for row in 0..<sidebar.outline.numberOfRows {
            for label in labels(row) {
                let shown = brightness(label.textColor, in: label)
                let contrast = abs(shown - (appearance == .aqua ? 0.93 : 0.15))
                #expect(contrast > 0.25, "\(label.stringValue): \(shown)")
            }
        }
        let row = try #require(
            (0..<sidebar.outline.numberOfRows).first {
                (sidebar.outline.item(atRow: $0) as? NavigatorNode)?.ref?.shortName == "login"
            })
        sidebar.stage.window.makeKeyAndOrderFront(nil)
        sidebar.stage.window.makeFirstResponder(sidebar.outline)
        sidebar.outline.selectRowIndexes([row], byExtendingSelection: false)
        let rowView = try #require(sidebar.outline.rowView(atRow: row, makeIfNecessary: true))
        rowView.isEmphasized = true
        let label = try #require(labels(row).first)
        #expect(brightness(label.textColor, in: label) > 0.95)
        sidebar.outline.deselectAll(nil)
        #expect(label.textColor == ColorToken.textPrimary.nsColor)
    }
}
