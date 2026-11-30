import AppKit
import DesignSystem
import GitCore
import Services
import SwiftUI

struct NewWorktreeSheet: View {
    let controller: OperationsController
    let context: WorktreeCreationContext
    @State private var mode = "new"
    @State private var branch = ""
    @State private var existing = ""
    @State private var destination = ""
    @State private var openAfter = true
    @State private var submitting = false
    @State private var error: String?

    var body: some View {
        SheetScaffold(title: "Create Worktree", subtitle: controller.repositoryName, width: 520) {
            Text("Work on another branch in a separate folder, sharing this repository’s history.")
                .typeStyle(.callout).foregroundStyle(.token(.textSecondary))
            Picker("Check out", selection: $mode) {
                Text("New branch").tag("new")
                Text("Existing branch").tag("existing")
                Text("Detached commit").tag("detached")
            }
            if mode == "new" {
                TextField("New branch name", text: $branch).textFieldStyle(.roundedBorder)
            } else if mode == "existing" {
                if context.branches.isEmpty {
                    Text("All local branches are already checked out. Create a new branch or use a detached commit.")
                        .typeStyle(.caption).foregroundStyle(.token(.textSecondary))
                } else {
                    Picker("Branch", selection: $existing) {
                        ForEach(context.branches, id: \.self) { Text($0).tag($0) }
                    }
                }
            }
            if mode != "existing" {
                LabeledContent("Starting commit", value: String(context.commit.prefix(12)))
                    .typeStyle(.monoCaption)
            }
            HStack {
                TextField("Destination folder", text: $destination).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Worktree destination folder")
                Button("Choose…", action: chooseDestination)
            }
            Toggle("Open worktree after creating", isOn: $openAfter)
            if let error {
                Text(error).typeStyle(.caption).foregroundStyle(.token(.statusDanger))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        } buttons: {
            Button("Cancel", action: controller.cancelSheet).keyboardShortcut(.cancelAction).disabled(submitting)
            Button(submitting ? "Creating…" : "Create Worktree", action: create)
                .keyboardShortcut(.defaultAction)
                .disabled(
                    submitting || destination.isEmpty || (mode == "new" && branch.isEmpty)
                        || (mode == "existing" && existing.isEmpty))
        }
        .disabled(submitting)
        .interactiveDismissDisabled(submitting)
        .onAppear {
            mode = context.detached ? "detached" : "new"
            existing = context.branches.first ?? ""
            destination =
                URL(fileURLWithPath: controller.session.path).deletingLastPathComponent()
                .appendingPathComponent(controller.repositoryName + "-worktree").path
        }
    }

    private func chooseDestination() {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSSavePanel()
        panel.title = "Worktree Folder"
        panel.prompt = "Choose"
        panel.nameFieldStringValue = URL(fileURLWithPath: destination).lastPathComponent
        panel.directoryURL = URL(fileURLWithPath: destination).deletingLastPathComponent()
        panel.beginSheetModal(for: window) { response in
            if response == .OK, let path = panel.url?.path { destination = path }
        }
    }

    private func create() {
        let source: WorktreeSource
        switch mode {
        case "new": source = .newBranch(name: branch, commit: context.commit)
        case "existing": source = .existingBranch(existing)
        default: source = .detached(context.commit)
        }
        let path = (destination as NSString).expandingTildeInPath
        submitting = true
        error = nil
        Task {
            let result = await controller.session.addWorktree(at: path, source: source, expected: context.expected)
            submitting = false
            switch result {
            case .success:
                controller.cancelSheet()
                if openAfter { controller.model.open(URL(fileURLWithPath: path)) }
            case .failure(let failure): error = failure.title + " " + failure.explanation
            }
        }
    }
}
