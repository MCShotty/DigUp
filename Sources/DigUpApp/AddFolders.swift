import AppKit
import DigUpKit
import SwiftUI

/// Settings → Folders → Add Folders…: a non-modal window like onboarding's folder step (avoiding nested sheets when
/// "Choose Another Folder…" opens an NSOpenPanel). It lists the usual folders that aren't searched yet and any other
/// folder you choose, each with what's in it, how long its first pass takes and its subfolders; nothing changes until
/// Add. With nothing left to suggest, it starts from the open panel.
///
/// With `code`, Settings → Code's: folders for code search, each opening to its repos, with how long reading them
/// takes and how much room their index needs.
final class AddFoldersController: NSObject, NSWindowDelegate {
    private unowned let app: AppController
    private(set) var choices: FolderChoices?
    private var sheet: NSWindow?
    let code: Bool
    /// The folders changed (Settings refreshes its list).
    var onAdded: () -> Void = {}

    init(app: AppController, code: Bool = false) {
        self.app = app
        self.code = code
        super.init()
    }

    var isOpen: Bool { choices != nil }

    func begin(on window: NSWindow?) {
        guard choices == nil else {
            if let sheet, !AppController.offscreen { app.present(sheet) }
            return
        }
        let settings = app.model.settings
        let selection = code
            ? FolderSelection(skipped: settings.codeExcluded.map(\.path), kept: settings.codeRoots.map(\.path))
            : FolderSelection(skipped: settings.excludedFolders.map(\.path), kept: settings.roots.map(\.path))
        if code, UserDefaults.standard.string(forKey: "codeLocations") == nil {
            let choices = FolderChoices(rows: [], selection: selection, types: [], code: true)
            choices.loading = true
            self.choices = choices
            present(choices, on: window)
            let searchedRoots = settings.roots
            Task { [weak self] in
                let found = await Task.detached(priority: .userInitiated) {
                    CodeFolders.candidates(searched: searchedRoots)
                }.value
                guard let self, self.choices === choices else { return }
                let suggestions = found.filter { !selection.isSearched($0.path) }
                choices.loading = false
                if !suggestions.isEmpty {
                    choices.add(suggestions)
                }
                log("add code folders: \(choices.rows.count) to choose from")
            }
            return
        }
        let suggestions = (code ? CodeFolders.candidates(searched: settings.roots) : OnboardingState.candidates())
            .filter { !selection.isSearched($0.path) }
        let choices = FolderChoices(rows: suggestions, selection: selection, types: code ? [] : settings.excludedTypes,
                                    code: code)
        self.choices = choices
        // Snapshot runs never put an open panel on screen (-debugChoices picks folders instead).
        guard suggestions.isEmpty, !AppController.offscreen else { return present(choices, on: window) }
        app.pickFolders(for: window, prompt: "Add folders") { [weak self] picked in
            guard let self, self.choices === choices else { return }
            guard !picked.isEmpty else {
                self.choices = nil
                return
            }
            choices.add(picked)
            present(choices, on: window)
        }
    }

    private func present(_ choices: FolderChoices, on window: NSWindow?) {
        let view = AddFoldersView(choices: choices,
                                  pick: { [weak self] in self?.pick() },
                                  cancel: { [weak self] in self?.end() },
                                  add: { [weak self] in self?.add() })
        let panel = NSWindow(contentViewController: NSHostingController(rootView: view))
        panel.styleMask = [.titled, .closable]
        panel.title = code ? "Add Code Folders" : "Add Folders"
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.setContentSize(NSSize(width: LayoutMetrics.contentWidth + 40, height: 540))
        if let parent = window, parent.isVisible {
            let parentFrame = parent.frame
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: parentFrame.midX - size.width / 2,
                                         y: parentFrame.midY - size.height / 2))
        } else {
            panel.center()
        }
        self.sheet = panel
        choices.startEstimates()
        if !choices.loading { log("add folders: \(choices.rows.count) to choose from") }
        guard !AppController.offscreen else { return }   // snapshot runs draw it without showing it
        app.present(panel)
    }

    private func pick() {
        app.pickFolders(for: sheet, prompt: "Add folders") { [weak self] picked in
            guard !picked.isEmpty else { return }
            self?.choices?.add(picked)
        }
    }

    func add() {
        guard let choices else { return }
        log("add \(code ? "code " : "")folders: \(choices.roots.map { tildePath($0.path) })"
            + (choices.skipped.isEmpty ? "" : " minus \(choices.skipped.map { tildePath($0.path) })"))
        if code {
            app.applyCodeFolders(choices.roots, excluded: choices.skipped)
        } else {
            app.applyFolders(choices.roots, excluded: choices.skipped)
        }
        end()
        onAdded()
    }

    func end() {
        let window = sheet
        sheet = nil
        choices = nil
        window?.delegate = nil
        window?.close()
        window?.contentViewController = nil
        app.windowClosed()
    }

    func windowWillClose(_ notification: Notification) {
        let window = sheet
        sheet = nil
        choices = nil
        window?.contentViewController = nil
        app.windowClosed()
    }

    func snapshot(to url: URL) throws {
        try Snapshot.write(sheet, to: url)
    }
}

private struct AddFoldersView: View {
    let choices: FolderChoices
    let pick: () -> Void
    let cancel: () -> Void
    let add: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                if choices.code {
                    StepTitle(title: "Add code folders",
                              subtitle: "Open a folder to pick specific repositories. Code is searched separately with code:.")
                } else {
                    StepTitle(title: "Add folders to search",
                              subtitle: "Open a folder to pick specific subfolders.")
                }
                ScrollView {
                    if choices.code, !choices.loading, choices.rows.isEmpty {
                        Text("No code folders found in your home folder. Add folders that hold your repositories.")
                            .font(Typography.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.bottom, 6)
                    }
                    FolderList(choices: choices, addTitle: "Choose another folder…", add: pick)
                    if choices.code { CodeFolderNote().padding(.top, 8) }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .frame(width: LayoutMetrics.contentWidth)
            .padding(.horizontal, 20)
            .padding(.top, 24)
            .padding(.bottom, 12)
            Divider()
            HStack(spacing: 12) {
                Spacer(minLength: 8)
                Text(summary)
                    .font(Typography.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(choices.code ? "Add code folders" : "Add folders", action: add)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!choices.changesSomething)
            }
            .controlSize(.large)
            .padding(.horizontal, 20)
            .frame(height: 60)
        }
        .frame(width: LayoutMetrics.contentWidth + 40, height: 540)
    }

    private var summary: String {
        guard !choices.loading else { return "Finding folders…" }
        guard choices.changesSomething else { return "Select folders to add" }
        guard choices.estimatesDone else { return "Estimating folders…" }
        let time = choices.totalSeconds < 1 ? "< 1 s" : "about \(roughDuration(choices.totalSeconds))"
        if choices.code {
            return "Adds \(time) of indexing and \(roughBytes(choices.totalBytes))"
        }
        let later = choices.totalLaterSeconds
        return "Adds \(time) of indexing"
            + (later >= 30 ? ", plus \(roughDuration(later)) for long files" : "")
    }
}

/// What code search leaves out, under a list of code folders.
struct CodeFolderNote: View {
    var body: some View {
        Label {
            Text("Indexes source files, notebooks, and docs. Skips gitignored, vendored, generated, data, and secret files.")
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "info.circle")
        }
        .font(Typography.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
    }
}
