import AVKit
import AppKit
import DigUpKit
import Observation
import Quartz
import SwiftUI

/// The search window, for the searches the panel is too small for: a big field, kind filters with counts, the results
/// as a grid of pictures, and the selected one in a preview pane with why it matched. The Dock icon shows while it's
/// open, and closing it frees its views (the app goes back to its idle size).
final class SearchWindowController: NSObject, NSWindowDelegate {
    let search: SearchModel
    private unowned let app: AppController
    private var window: QuickLookWindow?
    private var keyMonitor: Any?
    private var mouseMonitor: Any?

    init(app: AppController) {
        self.app = app
        search = SearchModel(engine: app.engine)
        super.init()
        search.onSelectionChanged = { [weak self] in
            if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
                self?.updateQuickLook()
            }
        }
    }

    var isVisible: Bool { window?.isVisible == true }

    func show(query: String? = nil, kind: ResultGroupKind? = nil) {
        app.engine.prewarm()
        let window = self.window ?? makeWindow()
        if !app.model.hasCode, search.filter == .code {
            search.setFilter(nil)
        }
        if let query {
            search.set(query: query, filter: kind)
        } else {
            search.resumeIfNeeded()
        }
        app.present(window)
        if !AppController.offscreen {
            if let field = search.field {
                window.makeFirstResponder(field)
            } else {
                search.focusOnAttach = true
            }
        }
        installKeyMonitor()
    }

    func close() {
        window?.close()
    }

    private func makeWindow() -> QuickLookWindow {
        let window = QuickLookWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 700),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                     backing: .buffered, defer: false)
        // An empty unified toolbar makes the title bar tall enough for the search field to sit beside the window
        // buttons.
        window.toolbar = NSToolbar(identifier: "DigUpSearch")
        window.toolbarStyle = .unified
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "DigUp"
        window.minSize = NSSize(width: 820, height: 520)
        window.isReleasedWhenClosed = false
        window.delegate = self
        // The frame is remembered in the app's real defaults, so dev runs (their own -defaultsSuite) don't keep it.
        if UserDefaults.standard.string(forKey: "defaultsSuite") == nil {
            window.setFrameAutosaveName("DigUpSearchWindow")
        }
        window.contentView = NSHostingView(rootView: SearchWindowView(search: search, model: app.model, app: app))
        if window.frame.origin == .zero { window.center() }
        self.window = window
        return window
    }

    func windowWillClose(_ notification: Notification) {
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().orderOut(nil)
        }
        removeKeyMonitor()
        search.cancel()
        if let key = search.selectedRow?.previewKey { PreviewPlayback.shared.stop(for: key) }
        window?.contentView = nil
        window = nil
        app.windowClosed()
    }

    func snapshot(to url: URL) throws {
        try Snapshot.write(window, to: url)
    }

    // MARK: Keys

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window else { return event }
            // Keys typed here, or in Quick Look while this window is the one showing it (not the panel's).
            let previewing = QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
                && event.window === QLPreviewPanel.shared() && QLPreviewPanel.shared().dataSource === window
            guard event.window === window || previewing else { return event }
            return handle(event) ? nil : event
        }
        // A click back in the search field: Space and ← → type again (after a click on a result, they were its).
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self, let window, event.window === window, let field = search.field else { return event }
            if field.bounds.contains(field.convert(event.locationInWindow, from: nil)) { search.editing() }
            return event
        }
    }

    private func removeKeyMonitor() {
        for monitor in [keyMonitor, mouseMonitor].compactMap({ $0 }) { NSEvent.removeMonitor(monitor) }
        keyMonitor = nil
        mouseMonitor = nil
    }

    private var controlOrMediaHasFocus: Bool {
        var responder = window?.firstResponder
        while let current = responder {
            if current is NSButton || current is AVPlayerView || current is NSSegmentedControl
                || current is NSSlider || current is NSPopUpButton {
                return true
            }
            if let view = current as? NSView {
                responder = view.superview
            } else {
                break
            }
        }
        return false
    }

    /// Arrows move through the grid (← → only once you've arrowed, so they still move the cursor while you type),
    /// ↩ opens, ⌘↩ reveals, Space previews, ⌘C copies, ⌥⌘C copies path, Esc closes the preview or clears the search.
    private func handle(_ event: NSEvent) -> Bool {
        // An input method is composing (Japanese, Chinese…): ↩, the arrows and Esc are its keys until it's done.
        if (search.field?.currentEditor() as? NSTextView)?.hasMarkedText() == true { return false }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let previewing = QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
        let key = event.charactersIgnoringModifiers?.lowercased()
        var handled = true
        switch event.keyCode {
        case 125, 126:   // ↓ ↑
            guard modifiers.isEmpty else { return false }
            search.move(by: event.keyCode == 125 ? search.columns : -search.columns)
        case 123, 124:   // ← →
            guard modifiers.isEmpty, search.navigated || previewing else { return false }
            search.move(by: event.keyCode == 124 ? 1 : -1)
        case 36, 76:   // ↩
            if event.window === window, controlOrMediaHasFocus { return false }
            if search.selection == SearchPanelController.weakerToggle, modifiers.isEmpty {
                search.toggleWeaker()
                return true
            }
            guard let row = search.selectedRow else { return false }
            if modifiers == .command {
                NSWorkspace.shared.activateFileViewerSelecting([row.url])
            } else if modifiers.isEmpty {
                search.open(row)
            } else {
                return false
            }
        case 49 where modifiers.isEmpty && (search.navigated || previewing) && search.selection != nil:   // Space
            if !previewing, controlOrMediaHasFocus { return false }
            if search.selection == SearchPanelController.weakerToggle, !previewing {
                search.toggleWeaker()
            } else {
                toggleQuickLook()
            }
        case 18...23 where modifiers == .command:   // ⌘1 all, ⌘2…⌘6 one kind
            let kinds: [ResultGroupKind?] = [nil] + ResultGroupKind.files
            let index = [18, 19, 20, 21, 23, 22].firstIndex(of: Int(event.keyCode)) ?? 0   // key codes of 1…6
            search.setFilter(kinds[index])
        case 26 where modifiers == .command && app.model.hasCode:   // ⌘7: code
            search.setFilter(.code)
        case 53:   // Esc
            if previewing {
                QLPreviewPanel.shared().orderOut(nil)
            } else if !search.query.isEmpty {
                search.query = ""
            } else {
                return false
            }
        default:
            handled = false
        }
        if !handled, let key {
            if modifiers == .command, key == "y" {   // ⌘Y
                toggleQuickLook()
                handled = true
            } else if modifiers == .command, key == "c" {   // ⌘C
                // Don't hijack copying selected text from the preview pane or query field before navigating results.
                let activeTextView = window?.firstResponder as? NSTextView
                let previewTextSelected = activeTextView != nil && activeTextView !== search.field?.currentEditor()
                    && (activeTextView?.selectedRange().length ?? 0) > 0
                let queryTextSelected = (search.field?.currentEditor()?.selectedRange.length ?? 0) > 0
                if previewTextSelected || (queryTextSelected && !search.navigated) { return false }
                guard let row = search.selectedRow else { return false }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([row.url as NSURL])
                search.flash("Copied \(row.name)")
                handled = true
            } else if modifiers == [.command, .option], key == "c" {   // ⌥⌘C: Copy Path
                guard let row = search.selectedRow else { return false }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.url.path, forType: .string)
                search.flash("Copied path of \(row.name)")
                handled = true
            }
        }
        guard handled else { return false }
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible { updateQuickLook() }
        return true
    }

    func toggleQuickLook() {
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible {
            panel.orderOut(nil)
        } else if search.selectedRow != nil, let panel = QLPreviewPanel.shared() {
            updateQuickLook()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    /// Quick Look shows the selected result at its page or moment.
    private func updateQuickLook() {
        window?.previewURL = search.selectedRow?.url
        QLPreviewPanel.shared().reloadData()
        QuickLookMoment.show(search.selectedRow, in: QLPreviewPanel.shared())
    }
}

/// A window that hands Quick Look the selected file (Space / ⌘Y).
final class QuickLookWindow: NSWindow, QLPreviewPanelDataSource {
    var previewURL: URL?

    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { panel.dataSource = self }
    }

    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { panel.dataSource = nil }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        previewURL as NSURL?
    }
}

/// The window's query: keyword and meaning results together after a short pause in typing, optionally of one kind.
@Observable
final class SearchModel {
    var query = "" {
        didSet { if !suppressRun, query != oldValue { run() } }
    }
    var filter: ResultGroupKind? {
        didSet { if !suppressRun, filter != oldValue { run() } }
    }
    private(set) var results = ResultSet.empty
    /// Results per kind for the query, whatever the filter (the counts on the kind buttons).
    private(set) var counts: [ResultGroupKind: Int] = [:]
    private(set) var hasResults = false
    /// Whether `results` currently holds code-index rows (prevents cross-index segmentID lookups during mode switches).
    private(set) var resultsAreCode = false
    /// What the window shows instead of results: "code:" or empty Code filter (what to type), or code search off.
    private(set) var codePhase: SearchPhase?
    /// Transient feedback in the status bar ("Copied …").
    private(set) var note: String?
    var selection: String?
    var showWeaker = false
    var showsPreview = true
    /// You moved the selection with the arrow keys since the last edit: Space and ← → act on results then.
    private(set) var navigated = false
    /// The grid's columns right now (↑ ↓ move by a row).
    var columns = 4
    @ObservationIgnored weak var field: NSTextField?
    @ObservationIgnored var focusOnAttach = false
    @ObservationIgnored var onSelectionChanged: (() -> Void)?
    @ObservationIgnored private let engine: Engine
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var noteTask: Task<Void, Never>?
    @ObservationIgnored private var suppressRun = false

    init(engine: Engine) {
        self.engine = engine
    }

    /// Selectable row identifiers in order, including the weaker-matches fold row when present.
    var rowIDs: [String] {
        results.ranked.map(\.id)
            + (results.weaker.isEmpty ? [] : [SearchPanelController.weakerToggle])
            + (showWeaker ? results.weaker.map(\.id) : [])
    }

    /// Every result shown, in order (strong ones, then the weaker ones once they're unfolded).
    var rows: [ResultRow] { results.ranked + (showWeaker ? results.weaker : []) }

    /// A search of code: the Code filter, or "code:" typed.
    var isCode: Bool { filter == .code || CodeQuery.text(of: query) != nil }
    var selectedRow: ResultRow? {
        if selection == SearchPanelController.weakerToggle { return nil }
        return rows.first { $0.id == selection } ?? rows.first
    }

    func attachField(_ field: NSTextField) {
        self.field = field
        guard focusOnAttach else { return }
        focusOnAttach = false
        DispatchQueue.main.async { [weak self] in
            guard let self, let field = self.field else { return }
            field.window?.makeFirstResponder(field)
        }
    }

    func toggleWeaker() {
        showWeaker.toggle()
        selection = SearchPanelController.weakerToggle
        navigated = true
    }

    private var needsSearch: Bool {
        !hasResults && codePhase == nil && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Sets query and filter together in a single search pass.
    func set(query: String, filter: ResultGroupKind?) {
        guard self.query != query || self.filter != filter || (needsSearch && task == nil) else { return }
        suppressRun = true
        self.filter = filter
        self.query = query
        suppressRun = false
        run()
    }

    /// Restarts a search that was cancelled when the window closed before results arrived.
    func resumeIfNeeded() {
        guard needsSearch, task == nil else { return }
        run()
    }

    /// Switches the kind filter; leaving code mode strips any leading "code:" prefix so the click takes effect.
    func setFilter(_ newFilter: ResultGroupKind?) {
        var nextQuery = query
        if newFilter != .code, let stripped = CodeQuery.text(of: query) {
            nextQuery = stripped
        }
        set(query: nextQuery, filter: newFilter)
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func flash(_ text: String) {
        note = text
        noteTask?.cancel()
        noteTask = Task {
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            note = nil
        }
    }

    /// A click on a result: like the arrow keys, it makes Space and ← → act on the results.
    func select(_ row: ResultRow) {
        selection = row.id
        navigated = true
        onSelectionChanged?()
    }

    /// A click in the search field: keys are the text's again.
    func editing() {
        navigated = false
    }

    /// Puts the cursor in the search field (a click on the empty window lands there).
    func focusField() {
        guard let field, field.currentEditor() == nil else { return }
        field.window?.makeFirstResponder(field)
    }

    /// The file in its app, at the page or moment that matched when the app can be told where.
    func open(_ row: ResultRow) {
        engine.open(row)
    }

    /// Opens a folded near-duplicate sibling path and records it for local click-through ranking boosts.
    func open(path: String, isCode: Bool = false) {
        engine.open(path: path, isCode: isCode)
    }

    func move(by step: Int) {
        let ids = rowIDs
        guard !ids.isEmpty else { return }
        let index = selection.flatMap { ids.firstIndex(of: $0) } ?? 0
        selection = ids[max(0, min(ids.count - 1, index + step))]
        navigated = true
    }

    private func run() {
        generation += 1
        let current = generation
        task?.cancel()
        navigated = false
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = isCode
        let text = CodeQuery.text(of: typed) ?? typed
        codePhase = nil
        guard !typed.isEmpty else {
            results = .empty
            counts = [:]
            selection = nil
            hasResults = false
            resultsAreCode = code
            if code { codePhase = engine.hasCode ? .codeHint : .codeOff }
            return
        }
        if code, !engine.hasCode || text.isEmpty {
            results = .empty
            counts = [:]
            selection = nil
            hasResults = false
            resultsAreCode = true
            codePhase = engine.hasCode ? .codeHint : .codeOff
            return
        }
        // Clear stale rows immediately when switching between file and code indexes so CodeResultsList / PreviewPane
        // never read main-index segment IDs from codeStore (or vice versa).
        if code != resultsAreCode {
            results = .empty
            selection = nil
            hasResults = false
            resultsAreCode = code
        }
        engine.embedAhead(text, code: code, scope: "window")
        let filter = self.filter
        let showAt = ContinuousClock.now + SearchPanelController.typingPause
        if code {
            task = Task {
                let vector = await engine.embedQuery(text, code: true, scope: "window")
                guard !Task.isCancelled, current == generation else { return }
                let outcome = await engine.searchOutcome(text, vector: vector, prefixLast: false, limit: 120, code: true)
                try? await Task.sleep(until: showAt, tolerance: .milliseconds(1), clock: .continuous)
                guard !Task.isCancelled, current == generation else { return }
                counts = [.code: outcome.strongCount]
                resultsAreCode = true
                results = ResultSet(outcome.hits, strongCount: outcome.strongCount, query: text, isCode: true)
                showWeaker = false
                if !rowIDs.contains(where: { $0 == selection }) { selection = rows.first?.id }
                hasResults = true
                log("window: code \"\(text)\": \(results.ranked.count) results + \(results.weaker.count) weaker")
            }
            return
        }
        task = Task {
            let vector = await engine.embedQuery(text, scope: "window")
            guard !Task.isCancelled, current == generation else { return }
            let all = await engine.searchOutcome(text, vector: vector, prefixLast: false, limit: 120)
            guard !Task.isCancelled, current == generation else { return }
            let shown = filter == nil ? all : await engine.searchOutcome(text, vector: vector, prefixLast: false,
                                                                           kinds: filter!.kinds, limit: 120)
            try? await Task.sleep(until: showAt, tolerance: .milliseconds(1), clock: .continuous)
            guard !Task.isCancelled, current == generation else { return }
            var counts: [ResultGroupKind: Int] = [:]
            for hit in all.hits.prefix(all.strongCount) { counts[ResultGroupKind(hit.kind), default: 0] += 1 }
            self.counts = counts
            resultsAreCode = false
            results = ResultSet(shown.hits, strongCount: shown.strongCount, query: text)
            showWeaker = false
            if !rowIDs.contains(where: { $0 == selection }) { selection = rows.first?.id }
            hasResults = true
            log("window: \"\(text)\"\(filter.map { " in \($0.title)" } ?? ""): \(results.ranked.count) results "
                + "+ \(results.weaker.count) weaker")
        }
    }
}

// MARK: Views

struct SearchWindowView: View {
    @Bindable var search: SearchModel
    let model: AppModel
    let app: AppController
    @State private var fieldFocused = false

    private var trimmedQuery: String {
        search.query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Keep the 324pt preview column reserved during active search loading and results to prevent grid reflow.
    private var showsPreviewColumn: Bool {
        search.showsPreview && model.hasAnyFolders && !trimmedQuery.isEmpty && search.codePhase == nil
            && (!search.hasResults || !search.results.isEmpty)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if showsPreviewColumn {
                    Divider()
                    previewSidebar
                        .frame(width: 324)
                        .background(Color.primary.opacity(0.025))
                }
            }
            Divider()
            statusBar
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 820, minHeight: 520)
        .onChange(of: model.hasCode) { _, hasCode in
            if !hasCode, search.filter == .code {
                search.setFilter(nil)
            }
        }
    }

    @ViewBuilder private var previewSidebar: some View {
        if search.hasResults, let row = search.selectedRow {
            VStack(spacing: 0) {
                ScrollView {
                    PreviewPane(row: row, imageSize: CGSize(width: 292, height: 230),
                                open: { search.open(row) },
                                openSibling: { search.open(path: $0, isCode: row.kind == .code) })
                        .padding(16)
                }
                Divider()
                PreviewActions(row: row, open: { search.open(row) },
                               reveal: { NSWorkspace.shared.activateFileViewerSelecting([row.url]) })
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }
        } else if search.hasResults, search.selection == SearchPanelController.weakerToggle {
            WeakerExplainer(count: search.results.weaker.count, expanded: search.showWeaker)
                .padding(16)
        } else {
            VStack(spacing: 0) {
                PreviewSkeleton(imageSize: CGSize(width: 292, height: 230))
                    .padding(16)
                Divider()
                HStack(spacing: 8) {
                    SkeletonBar(width: 72, height: 22, cornerRadius: 6)
                    SkeletonBar(width: 108, height: 22, cornerRadius: 6)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 9) {
                    Image(systemName: search.isCode ? FileKind.code.symbol : "magnifyingglass")
                        .font(.system(size: Typography.iconMedium, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22)
                    SearchField(text: $search.query, fontSize: Typography.headingSize, placeholder: placeholder,
                                onMake: { search.attachField($0) }, onFocus: { fieldFocused = $0 })
                    if !search.query.isEmpty {
                        ClearSearchButton { search.query = "" }
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 38)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.06)))
                // Where typing goes, as a Mac text field shows it: a ring in the accent color while it has the cursor.
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(fieldFocused ? 0.6 : 0), lineWidth: 2))
                ToolbarIconButton(symbol: "sidebar.right", active: search.showsPreview,
                                  help: search.showsPreview ? "Hide preview" : "Show preview") {
                    search.showsPreview.toggle()
                }
                ToolbarIconButton(symbol: "gearshape", active: false, help: "Settings (⌘,)") {
                    app.showSettings()
                }
            }
            .padding(.leading, 78)   // beside the window buttons
            .frame(height: 52)
            KindFilters(search: search, showsCode: model.hasCode)
        }
        .padding(.horizontal, LayoutMetrics.horizontalMargin)
        .padding(.bottom, 10)
    }

    @ViewBuilder private var content: some View {
        let trimmed = trimmedQuery
        if !model.hasAnyFolders {
            EmptyStateView(symbol: "folder",
                           title: "Choose folders to search",
                           message: "DigUp only searches the folders you pick.",
                           actionTitle: "Choose folders…",
                           action: { app.chooseFolders() })
        } else if let phase = search.codePhase {
            CodePromptView(isOff: phase == .codeOff,
                           examples: search.filter == .code ? CodePromptView.windowExamples : CodePromptView.panelExamples,
                           chooseFolders: { app.chooseCodeFolders() },
                           tryExample: { search.query = $0 })
        } else if trimmed.isEmpty {
            if !model.hasFolders, model.hasCode {
                CodePromptView(isOff: false,
                               examples: CodePromptView.windowExamples,
                               chooseFolders: { app.chooseCodeFolders() },
                               tryExample: { search.set(query: $0, filter: .code) })
            } else {
                SearchHome(search: search, model: model, engine: app.engine)
            }
        } else if !search.hasResults {
            if search.isCode {
                CodeListSkeleton()
            } else {
                ResultsGridSkeleton()
            }
        } else if search.results.isEmpty {
            EmptyStateView(symbol: search.resultsAreCode ? FileKind.code.symbol : "magnifyingglass",
                           title: "No results for “\(trimmed)”",
                           message: search.resultsAreCode
                               ? "Try describing what the code does or a symbol name."
                               : "Try describing what you would see or hear, or words from the file.")
        } else if search.resultsAreCode {
            CodeResultsList(search: search)
        } else {
            ResultsGrid(search: search)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 10) {
            if let progress = model.progress {
                ProgressView(value: progress).progressViewStyle(.circular).controlSize(.mini)
            }
            // What's indexed: a click shows the folders and their progress.
            Button {
                app.showSettings(model.hasFolders ? .folders : .code)
            } label: {
                HStack(spacing: 5) {
                    if model.hasError {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Brand.warningText)
                    }
                    Text(model.statusLine)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .rowHover(cornerRadius: 5)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, -6)
            .lineLimit(1)
            .help("Folders and indexing")
            Spacer()
            if let note = search.note {
                Text(note).lineLimit(1)
            } else if search.hasResults, !trimmedQuery.isEmpty {
                Text((search.resultsAreCode ? nil : model.resultsCaveat) ?? resultCount).lineLimit(1)
            }
            if let version = model.updateAvailable {
                Button {
                    app.updates.checkNow()
                } label: {
                    Label("DigUp \(version) is available", systemImage: "arrow.down.circle.fill")
                        .foregroundStyle(Brand.warningText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .rowHover(cornerRadius: 5)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, -6)
                .help("See what's new and update")
            }
        }
        .font(Typography.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.horizontal, LayoutMetrics.horizontalMargin)
        .frame(height: 28)
    }

    private var placeholder: String {
        if search.filter == .code { return "Search code by behavior or symbol name…" }
        return model.hasCode ? "Search files, or type code:…" : "Search files…"
    }

    private var resultCount: String {
        let count = search.results.ranked.count
        return (count == 1 ? "1 result" : "\(count.formatted()) results")
            + (search.results.weaker.isEmpty ? "" : ", \(search.results.weaker.count.formatted()) weaker")
    }
}

private struct ClearSearchButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: Typography.iconMedium))
                .foregroundStyle(hovering ? .primary : .tertiary)
                .frame(width: 24, height: 24)
                .background(Circle().fill(hovering ? Color.primary.opacity(0.08) : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Clear search")
        .accessibilityLabel("Clear search")
    }
}

private struct ToolbarIconButton: View {
    let symbol: String
    let active: Bool
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: Typography.iconMedium))
                .foregroundStyle(active ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hovering ? Color.primary.opacity(0.08) : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// All, Screenshots 4, Images 9…: what the query found of each kind; click to see only that kind. With code search
/// on, Code after them: a search of code alone (as "code:" is).
private struct KindFilters: View {
    @Bindable var search: SearchModel
    var showsCode = false

    var body: some View {
        HStack(spacing: 6) {
            chip(title: "All", symbol: nil, count: nil, selected: search.filter == nil && !search.isCode) {
                search.setFilter(nil)
            }
            ForEach(ResultGroupKind.files, id: \.self) { kind in
                chip(title: kind.title, symbol: kind.symbol, count: search.isCode ? nil : search.counts[kind],
                     selected: search.filter == kind && !search.isCode) {
                    search.setFilter(search.filter == kind && !search.isCode ? nil : kind)
                }
            }
            if showsCode {
                Divider().frame(height: 16).padding(.horizontal, 4)
                chip(title: "Code", symbol: FileKind.code.symbol, count: search.isCode ? search.counts[.code] : nil,
                     selected: search.isCode, shortcut: 7) {
                    search.setFilter(search.isCode ? nil : .code)
                }
            }
        }
    }

    private func chip(title: String, symbol: String?, count: Int?, selected: Bool, shortcut: Int? = nil,
                      action: @escaping () -> Void) -> some View {
        let number = shortcut ?? (ResultGroupKind.files.firstIndex { $0.title == title }).map { $0 + 2 } ?? 1
        let shownCount = search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : count
        return KindFilterChip(title: title, symbol: symbol, count: shownCount, selected: selected,
                              shortcut: number, action: action)
    }
}

private struct KindFilterChip: View {
    let title: String
    let symbol: String?
    let count: Int?
    let selected: Bool
    let shortcut: Int
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).font(.system(size: Typography.captionSize)) }
                Text(title)
                if let count {
                    Text(count.formatted()).monospacedDigit().opacity(0.65)
                }
            }
            .font(Typography.captionMedium)
            .foregroundStyle(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(selected
                ? AnyShapeStyle(Color.accentColor.opacity(hovering ? 0.22 : 0.16))
                : AnyShapeStyle(Color.primary.opacity(hovering ? 0.1 : 0.06))))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("\(title) (⌘\(shortcut))")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ResultsGridSkeleton: View {
    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 176, maximum: 230), spacing: 14)],
                      alignment: .leading, spacing: 18) {
                ForEach(0..<12, id: \.self) { _ in GridCellSkeleton() }
            }
            .padding(LayoutMetrics.horizontalMargin)
        }
    }
}

private struct CodeListSkeleton: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(0..<8, id: \.self) { _ in CodeRowSkeleton() }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 12)
        }
    }
}

private struct ResultsGrid: View {
    @Bindable var search: SearchModel
    private static let cell = CGSize(width: 176, height: 132)

    var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.cell.width, maximum: 230), spacing: 14)],
                              alignment: .leading, spacing: 18) {
                        ForEach(search.results.ranked) { row in cell(row) }
                    }
                    .padding(LayoutMetrics.horizontalMargin)
                    if !search.results.weaker.isEmpty {
                        WeakerMatchesRow(count: search.results.weaker.count, expanded: search.showWeaker,
                                         selected: search.selection == SearchPanelController.weakerToggle) {
                            search.toggleWeaker()
                        }
                        .id(SearchPanelController.weakerToggle)
                        .padding(.horizontal, 8)
                        if search.showWeaker {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.cell.width, maximum: 230),
                                                         spacing: 14)], alignment: .leading, spacing: 18) {
                                ForEach(search.results.weaker) { row in cell(row).opacity(0.85) }
                            }
                            .padding(LayoutMetrics.horizontalMargin)
                        }
                    }
                }
                .onChange(of: search.selection) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
            .onAppear { updateColumns(geometry.size.width) }
            .onChange(of: geometry.size.width) { _, width in updateColumns(width) }
        }
    }

    private func updateColumns(_ width: CGFloat) {
        search.columns = max(1, Int((width - 32 + 14) / (Self.cell.width + 14)))
    }

    private func cell(_ row: ResultRow) -> some View {
        GridCellItem(row: row, selected: row.id == search.selectedRow?.id, search: search)
            .id(row.id)
    }
}

private struct GridCellItem: View {
    let row: ResultRow
    let selected: Bool
    let search: SearchModel
    @State private var hovering = false

    var body: some View {
        GridCell(row: row, selected: selected, hovering: hovering)
            .overlay(FileDragArea(url: row.url, openTitle: row.openTitle,
                                  onClick: { search.select(row) },
                                  onOpen: { search.open(row) },
                                  onHover: { hovering = $0 }))
    }
}

private struct GridCell: View {
    let row: ResultRow
    let selected: Bool
    let hovering: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // A fixed box the picture fills and is clipped to: a picture's own shape must never size the cell.
            Color.primary.opacity(0.05)
                .frame(height: 132)
                .frame(maxWidth: .infinity)
                .overlay {
                    if row.kind == .audio {
                        Image(systemName: "waveform")
                            .font(.system(size: Typography.iconLarge, weight: .light))
                            .foregroundStyle(.secondary)
                    } else {
                        MomentThumbnail(row: row)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(alignment: .topLeading) {
                    if row.kind != .image && row.kind != .screenshot && row.kind != .audio {
                        Image(systemName: row.kind.symbol)
                            .font(.system(size: Typography.captionSize, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(5)
                            .background(Circle().fill(.black.opacity(0.5)))
                            .padding(6)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if let place = row.place {
                        PlaceBadge(text: place, icon: row.placeSymbol, onImage: true).padding(6)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if row.duplicateCount > 0 {
                        SimilarCountBadge(count: row.duplicateCount, onImage: true).padding(6)
                    }
                }
                .overlay {
                    if selected {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Color.accentColor, lineWidth: 3)
                            .padding(-3)
                    }
                }
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title)
                    .font(Typography.bodyMedium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(row.folder)
                    .font(Typography.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .padding(.horizontal, 2)
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(hovering && !selected ? Color.primary.opacity(0.06) : Color.clear)
            .padding(-4))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.kind.title), \(row.name), \(row.reason)\(row.duplicateCount > 0 ? ", +\(row.duplicateCount) similar" : "")")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Code results, one under another: the file, where in its repo, the lines that matched, and why.
private struct CodeResultsList: View {
    @Bindable var search: SearchModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(search.results.ranked) { row in item(row) }
                    if !search.results.weaker.isEmpty {
                        WeakerMatchesRow(count: search.results.weaker.count, expanded: search.showWeaker,
                                         selected: search.selection == SearchPanelController.weakerToggle) {
                            search.toggleWeaker()
                        }
                        .id(SearchPanelController.weakerToggle)
                        .padding(.vertical, 6)
                        if search.showWeaker {
                            ForEach(search.results.weaker) { row in item(row).opacity(0.85) }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 12)
            }
            .onChange(of: search.selection) { _, id in
                if let id { proxy.scrollTo(id) }
            }
            .onAppear { search.columns = 1 }
        }
    }

    private func item(_ row: ResultRow) -> some View {
        CodeResultRowItem(row: row, selected: row.id == search.selectedRow?.id, search: search)
            .id(row.id)
    }
}

private struct CodeResultRowItem: View {
    let row: ResultRow
    let selected: Bool
    let search: SearchModel
    @State private var hovering = false

    var body: some View {
        CodeResultRow(row: row, selected: selected, hovering: hovering)
            .overlay(FileDragArea(url: row.url, openTitle: row.openTitle,
                                  onClick: { search.select(row) },
                                  onOpen: { search.open(row) },
                                  onHover: { hovering = $0 }))
    }
}

private struct CodeResultRow: View {
    let row: ResultRow
    let selected: Bool
    let hovering: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ThumbnailView(url: row.url, side: 30, iconOnly: true, cornerRadius: 5,
                          modified: row.modified.timeIntervalSince1970)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.title).font(Typography.bodySemibold).lineLimit(1)
                    if let place = row.place { PlaceBadge(text: place, icon: row.placeSymbol) }
                    if row.duplicateCount > 0 { SimilarCountBadge(count: row.duplicateCount) }
                    Text(row.folder)
                        .font(Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                if let excerpt = row.excerpt {
                    Text(highlighted(excerpt, size: Typography.captionSize, design: .monospaced))
                        .font(Typography.code)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(selected ? Color.accentColor.opacity(0.22)
                  : hovering ? Color.primary.opacity(0.06) : Color.clear))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Code, \(row.name), \(row.reason)\(row.duplicateCount > 0 ? ", +\(row.duplicateCount) similar" : "")")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A grid cell's picture: the video frame or PDF page that matched (from the preview cache), else Quick Look's.
private struct MomentThumbnail: View {
    let row: ResultRow
    @State private var image: NSImage?
    @Environment(\.displayScale) private var scale

    var body: some View {
        Group {
            if let image {
                // A page shows its top (its title), anything else its middle.
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: row.page == nil ? .center : .top)
            } else {
                Image(nsImage: FileIcons.icon(forPath: row.url.path))
                    .resizable()
                    .frame(width: 48, height: 48)
            }
        }
        .task(id: Previews.shared.key(row, 230, scale: scale)) {
            let side: CGFloat = 230
            image = Previews.shared.cached(row, side: side, scale: scale)
            if image == nil {
                let loaded = await Previews.shared.load(row, side: side, scale: scale)
                guard !Task.isCancelled else { return }
                image = loaded
            }
        }
    }
}

/// Nothing typed yet: clean heading, clickable example chips, what's in the index, and the shortcut.
private struct SearchHome: View {
    let search: SearchModel
    let model: AppModel
    let engine: Engine
    @State private var kinds: [FileKind: Int] = [:]

    private static let examples: [(text: String, kind: ResultGroupKind)] = [
        ("a screenshot of an error message", .screenshots), ("receipt", .documents), ("whiteboard notes", .images),
        ("someone laughing", .audio), ("a dog on the beach", .video), ("slides about the budget", .documents),
    ]

    private var refreshID: String {
        "\(model.status.files)|\(model.status.searchable)|\(model.settings.roots.map(\.path).joined(separator: ":"))"
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("Search your files")
                .font(Typography.title)
            FlowRow(spacing: 8) {
                ForEach(examples, id: \.text) { example in
                    ExampleChip(text: example.text, kind: example.kind) {
                        search.set(query: example.text, filter: nil)
                    }
                }
            }
            .frame(maxWidth: 560)
            .padding(.top, 18)
            VStack(spacing: 8) {
                if !kinds.isEmpty {
                    HStack(spacing: 8) {
                        KindCounts(counts: kinds)
                        Text("in \(folders)")
                    }
                } else if model.status.searchable > 0 {
                    Text("\(model.status.searchable.formatted()) files to search in \(folders)")
                }
                if let hotkey = model.hotkey {
                    HStack(spacing: 6) {
                        Keycaps(caps: hotkey.caps, size: Typography.captionSize)
                        Text("opens DigUp from any app")
                    }
                }
            }
            .font(Typography.caption.monospacedDigit())
            .foregroundStyle(.tertiary)
            .padding(.top, 26)
        }
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { search.focusField() }
        .task(id: refreshID) {
            var counts: [FileKind: Int] = [:]
            for summary in await engine.rootSummaries() { counts.merge(summary.kinds, uniquingKeysWith: +) }
            guard !Task.isCancelled else { return }
            kinds = counts
        }
    }

    /// With code search on, one of code's too.
    private var examples: [(text: String, kind: ResultGroupKind)] {
        Self.examples + (model.hasCode ? [("code: where the settings are saved", .code)] : [])
    }

    private var folders: String {
        let names = model.settings.roots.map(\.lastPathComponent)
        return names.count <= 3 ? names.formatted(.list(type: .and)) : "\(names.count.formatted()) folders"
    }
}

/// An example query: the kind it finds, the words; a click searches for it.
private struct ExampleChip: View {
    let text: String
    let kind: ResultGroupKind
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: kind.symbol)
                    .font(.system(size: Typography.captionSize, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(text)
            }
            .font(Typography.body)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.primary.opacity(hovering ? 0.1 : 0.06)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Search for “\(text)”")
        .onHover { hovering = $0 }
    }
}

/// Lays children out in rows, wrapping like text.
struct FlowRow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews)
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews) {
            var x = bounds.minX + (bounds.width - row.width) / 2
            for index in row.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: .unspecified)
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private func arrange(width: CGFloat, _ subviews: Subviews) -> [(items: [Int], width: CGFloat, height: CGFloat)] {
        var rows: [(items: [Int], width: CGFloat, height: CGFloat)] = []
        var current: (items: [Int], width: CGFloat, height: CGFloat) = ([], 0, 0)
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.items.isEmpty ? size.width : current.width + spacing + size.width
            if needed > width, !current.items.isEmpty {
                rows.append(current)
                current = ([index], size.width, size.height)
            } else {
                current = (current.items + [index], needed, max(current.height, size.height))
            }
        }
        if !current.items.isEmpty { rows.append(current) }
        return rows
    }
}
