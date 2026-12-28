import AppKit
import DigUpKit
import Observation
import Quartz
import SwiftUI

enum SearchPhase: Equatable {
    case empty       // nothing typed
    case words       // keyword results, meaning results on the way
    case meaning     // words + meaning: final
    case wordsOnly   // final, but there's no meaning search (the model is downloading, or the encoder failed)
    case codeHint    // "code:" and nothing yet: what to type
    case codeOff     // "code:" without code folders: how to turn code search on
}

/// The hotkey panel: type, see results grouped by kind with the selected one previewed big on the right, and open /
/// reveal / Quick Look / copy / drag them out.
///
/// Every keystroke shows keyword results at once (file names, OCR and document text, the last word as a prefix).
/// After a short pause in typing the query is embedded and the full hybrid results replace them. Results far weaker
/// than the best one are folded under "N weaker matches".
@Observable
final class SearchPanelController {
    static let width: CGFloat = 780
    static let listWidth: CGFloat = 330
    static let fieldHeight: CGFloat = 56
    static let expandedHeight: CGFloat = 480
    static let rowsPerGroup = 6
    static let typingPause: Duration = .milliseconds(120)
    /// The selectable row that folds and unfolds the weaker matches.
    static let weakerToggle = "\u{0}weaker"

    var query = "" {
        didSet { if query != oldValue { queryChanged() } }
    }
    private(set) var results = ResultSet.empty
    private(set) var showWeaker = false
    private(set) var selection: String?
    private(set) var phase = SearchPhase.empty
    /// The query is a search of code ("code: …"): the code index, and nothing else.
    private(set) var isCode = false
    private(set) var note: String?
    var encoder: EngineStatus.Encoder { model.status.encoder }

    @ObservationIgnored let model: AppModel
    @ObservationIgnored private let engine: Engine
    @ObservationIgnored private unowned let app: AppController
    @ObservationIgnored private var window: SearchPanelWindow?
    @ObservationIgnored weak var field: NSTextField?
    @ObservationIgnored private var pendingFocus = false
    @ObservationIgnored private var generation = 0
    /// The generation whose final (meaning) results are showing; late keyword results must not replace them.
    @ObservationIgnored private var finalGeneration = -1
    @ObservationIgnored private var wordTask: Task<Void, Never>?
    @ObservationIgnored private var meaningTask: Task<Void, Never>?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var mouseMonitor: Any?
    @ObservationIgnored private var resignObserver: NSObjectProtocol?
    @ObservationIgnored private var keyWindowObserver: NSObjectProtocol?
    @ObservationIgnored private var shownAt = Date.distantPast
    /// The panel took the Dock icon away from an open window (see `show()`); it comes back once the panel is gone.
    @ObservationIgnored private var withoutDockIcon = false
    @ObservationIgnored private var activity: NSObjectProtocol?
    /// True once ↑/↓ moved the selection since the last edit: then Space previews instead of typing a space.
    @ObservationIgnored private var navigated = false
    @ObservationIgnored private var typedAt = Date()
    @ObservationIgnored private var noteTask: Task<Void, Never>?
    /// Called when the final results for the current query are on screen (debug hooks use it).
    @ObservationIgnored var onFinalResults: (() -> Void)?
    /// Where ⌘C puts the file (debug runs use a private pasteboard so the real clipboard stays untouched).
    @ObservationIgnored var pasteboard = NSPasteboard.general

    init(app: AppController) {
        self.app = app
        model = app.model
        engine = app.engine
    }

    var isVisible: Bool { window?.isVisible == true }
    var windowNumber: Int { window?.windowNumber ?? 0 }
    var isPreviewing: Bool { QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible }
    /// The selectable rows in order: strong results group by group, the fold, then the weaker ones if unfolded.
    var rowIDs: [String] {
        results.groups.flatMap { $0.rows.map(\.id) }
            + (results.weaker.isEmpty ? [] : [Self.weakerToggle])
            + (showWeaker ? results.weaker.map(\.id) : [])
    }
    var rows: [ResultRow] { results.groups.flatMap(\.rows) + (showWeaker ? results.weaker : []) }
    var selectedRow: ResultRow? { rows.first { $0.id == selection } }

    func didMakeField(_ field: NSTextField) {
        self.field = field
        guard pendingFocus else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingFocus, self.isVisible else { return }
            self.focusSearchField()
        }
    }

    private func focusSearchField() {
        guard let window, let field else {
            pendingFocus = true
            return
        }
        pendingFocus = false
        window.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)   // like Spotlight: the last query, selected
    }

    // MARK: Showing

    func toggle() {
        isVisible ? hide() : show()
    }

    func show() {
        let started = Date()
        shownAt = started
        engine.prewarm()
        let window = self.window ?? makeWindow()
        placeWindow(window)
        if AppController.offscreen { return }
        // With a window open the app is regular (it has the Dock icon), and a regular app's windows don't join another
        // app's fullscreen Space: the panel would stay on the desktop it was last shown on, and macOS would switch
        // there. So unless you're in one of the app's windows already, the Dock icon steps away while the panel is up.
        if NSApp.activationPolicy() == .regular, !NSApp.isActive {
            NSApp.setActivationPolicy(.accessory)
            withoutDockIcon = true
        }
        // Activate for real: a background app's main thread drops to efficiency cores (App Nap), which can make
        // search 5× slower.
        bringAppToFront()
        window.ignoresMouseEvents = false
        window.canHide = true
        window.alphaValue = 1
        window.makeKeyAndOrderFront(nil)
        focusSearchField()
        installKeyMonitor()
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "Search panel open")
        }
        let shown = Date()
        DispatchQueue.main.async {
            // The next turn of the main loop, after the window's first layout and display.
            log("panel: shown in \(ms(since: started, until: shown)), drawn by \(ms(since: started))")
        }
    }

    func hide() {
        pendingFocus = false
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().orderOut(nil)
        }
        removeKeyMonitor()
        if let key = selectedRow?.previewKey { PreviewPlayback.shared.stop(for: key) }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        guard let window, window.isVisible else {
            DispatchQueue.main.async { [weak self] in self?.app.clearCachesIfIdle() }
            return
        }
        window.ignoresMouseEvents = true
        window.orderOut(nil)
        window.canHide = true
        if withoutDockIcon {
            withoutDockIcon = false
            // Back, unless the window it stepped away for closed meanwhile.
            if NSApp.windows.contains(where: {
                $0 !== window && $0.level == .normal && ($0.isVisible || $0.isMiniaturized)
            }) {
                NSApp.setActivationPolicy(.regular)
            }
        }
        DispatchQueue.main.async { [weak self] in self?.app.clearCachesIfIdle() }
    }

    // MARK: Searching

    private func queryChanged() {
        generation += 1
        let current = generation
        typedAt = Date()
        navigated = false
        wordTask?.cancel()
        meaningTask?.cancel()
        let wasCode = isCode
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let codeText = CodeQuery.text(of: typed)
        isCode = codeText != nil
        let code = isCode
        let text = codeText ?? typed
        guard !typed.isEmpty else {
            results = .empty
            selection = nil
            phase = .empty
            resizeWindow()
            return
        }
        // "code:" alone, or without code folders: what to do instead of results.
        if code, !model.hasCode || text.isEmpty {
            results = .empty
            selection = nil
            phase = model.hasCode ? .codeHint : .codeOff
            resizeWindow()
            return
        }
        if !code, !model.hasFolders {
            results = .empty
            selection = nil
            phase = .meaning
            resizeWindow()
            return
        }
        // Enter loading state immediately when expanding from empty/prompt or switching index modes.
        if phase == .empty || phase == .codeHint || phase == .codeOff || code != wasCode {
            results = .empty
            selection = nil
            phase = .words
            resizeWindow()
        } else if results.isEmpty {
            phase = .words
        }
        // Words now. The last word is probably half-typed, so it matches as a prefix.
        wordTask = Task {
            let started = Date()
            let outcome = await engine.searchOutcome(text, vector: nil, prefixLast: true, code: code)
            guard !Task.isCancelled, current == generation, finalGeneration != current else { return }
            show(outcome, query: text, phase: .words)
            log("search \"\(typed)\": words \(outcome.hits.count) hits in \(ms(since: started))")
        }
        // Meaning results show once typing pauses, but they're computed now (embedding, then search), so they're
        // ready by then: the pause is the whole wait.
        engine.embedAhead(text, code: code, scope: "panel")
        let showAt = ContinuousClock.now + Self.typingPause   // counted from the keystroke, not from when the task runs
        meaningTask = Task {
            let embedStarted = Date()
            let vector = await engine.embedQuery(text, code: code, scope: "panel")
            guard !Task.isCancelled, current == generation else { return }
            let searchStarted = Date()
            let outcome = await engine.searchOutcome(text, vector: vector, prefixLast: false, code: code)
            let searched = Date()
            try? await Task.sleep(until: showAt, tolerance: .milliseconds(1), clock: .continuous)
            guard !Task.isCancelled, current == generation else { return }
            finalGeneration = current
            let hasSemanticText = !ParsedQuery.parse(text).text.isEmpty
            show(outcome, query: text, phase: vector == nil && hasSemanticText ? .wordsOnly : .meaning)
            let shown = Date(), keystroke = typedAt
            log("search \"\(typed)\": \(vector == nil ? "words only" : "meaning") \(outcome.hits.count) hits "
                + "(\(results.strongRows.count) strong) · embed \(ms(since: embedStarted, until: searchStarted)) · "
                + "search \(ms(since: searchStarted, until: searched)) · shown \(ms(since: keystroke, until: shown)) after "
                + "the last keystroke")
            DispatchQueue.main.async {
                // The next turn of the main loop: the list and the preview pane have been laid out and drawn.
                log("search \"\(typed)\": drawn by \(ms(since: keystroke)) after the last keystroke")
            }
            onFinalResults?()
        }
    }

    private func show(_ outcome: Engine.SearchOutcome, query: String, phase: SearchPhase) {
        // Code is one group: it gets the room of all of them.
        results = ResultSet(outcome.hits, strongCount: outcome.strongCount, query: query,
                            rowsPerGroup: isCode ? Self.rowsPerGroup * 3 : Self.rowsPerGroup,
                            isCode: isCode)
        if !navigated { showWeaker = false }
        // Follow the top hit until you pick something with the arrow keys.
        if !navigated || !rowIDs.contains(where: { $0 == selection }) {
            selection = rowIDs.first
        }
        self.phase = phase
        resizeWindow()
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible { updateQuickLook() }
    }

    func toggleWeaker() {
        showWeaker.toggle()
        selection = Self.weakerToggle
        navigated = true
    }

    // MARK: Keys

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isVisible, self.owns(event) else { return event }
            return self.handle(event) ? nil : event
        }
        // A click back in the search field: Space types again (after a click on a result, it previewed).
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self, let field, event.window === field.window else { return event }
            if field.bounds.contains(field.convert(event.locationInWindow, from: nil)) { navigated = false }
            return event
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
        // Another of the app's windows came forward (⌘, or ⌘N while the panel was up): the panel steps away, like
        // Spotlight, rather than float over it and take its keys.
        keyWindowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self, let window, window !== self.window, !(window is QLPreviewPanel) else { return }
                if Date().timeIntervalSince(self.shownAt) < 0.5 {
                    // Activating the app can hand the key to its last window just after the panel opened: take it back.
                    self.window?.makeKey()
                } else {
                    self.hide()
                }
            }
        }
    }

    private func removeKeyMonitor() {
        for monitor in [keyMonitor, mouseMonitor].compactMap({ $0 }) { NSEvent.removeMonitor(monitor) }
        keyMonitor = nil
        mouseMonitor = nil
        for observer in [resignObserver, keyWindowObserver].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(observer)
        }
        resignObserver = nil
        keyWindowObserver = nil
    }

    /// Keys typed in the panel, or in Quick Look while the panel is the one showing it.
    private func owns(_ event: NSEvent) -> Bool {
        if event.window === window { return true }
        guard QLPreviewPanel.sharedPreviewPanelExists(), let preview = QLPreviewPanel.shared() else { return false }
        return event.window === preview && preview.dataSource === window
    }

    /// True when the key was handled here (it then doesn't reach the search field).
    private func handle(_ event: NSEvent) -> Bool {
        // An input method is composing (Japanese, Chinese…): ↩, the arrows and Esc are its keys until it's done.
        if (field?.currentEditor() as? NSTextView)?.hasMarkedText() == true { return false }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let previewing = QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
        switch event.keyCode {
        case 53:  // Esc
            if previewing { QLPreviewPanel.shared().orderOut(nil) } else { dismiss() }
            return true
        case 125, 126:  // ↓ ↑
            guard modifiers.isEmpty else { return false }
            guard !rowIDs.isEmpty else { return true }
            moveSelection(by: event.keyCode == 125 ? 1 : -1)
            navigated = true
            return true
        case 123, 124:  // ← →
            navigated = false
            return false
        case 36, 76:  // ↩, enter
            if selection == Self.weakerToggle, modifiers.isEmpty {
                toggleWeaker()
            } else if modifiers == .command {
                revealSelected()
            } else if modifiers.isEmpty {
                openSelected()
            } else {
                return false
            }
            return true
        case 49 where modifiers.isEmpty && (navigated || previewing) && selection != nil:  // Space
            if selection == Self.weakerToggle { toggleWeaker() } else { toggleQuickLook() }
            return true
        default:
            break
        }
        if modifiers == .command, let key = event.charactersIgnoringModifiers?.lowercased() {
            switch key {
            case "y":  // ⌘Y
                toggleQuickLook()
                return true
            case "o":  // ⌘O: the same search in the window, for a bigger look
                openInWindow()
                return true
            case "c":
                // ⌘C copies the selected file, except when text is selected in the preview pane or in the query field
                // before arrowing to a result (the panel opens with the last query selected).
                let activeTextView = window?.firstResponder as? NSTextView
                let previewTextSelected = activeTextView != nil && activeTextView !== field?.currentEditor()
                    && (activeTextView?.selectedRange().length ?? 0) > 0
                let queryTextSelected = (field?.currentEditor()?.selectedRange.length ?? 0) > 0
                if previewTextSelected || (queryTextSelected && !navigated) { return false }
                guard selectedRow != nil else { return false }
                copySelected()
                return true
            default:
                break
            }
        }
        return false
    }

    func moveSelection(by step: Int) {
        let ids = rowIDs
        guard !ids.isEmpty else { return }
        let index = selection.flatMap { ids.firstIndex(of: $0) } ?? -1
        selection = ids[max(0, min(ids.count - 1, index + step))]
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible { updateQuickLook() }
    }

    func select(_ row: ResultRow) {
        selection = row.id
        navigated = true
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible { updateQuickLook() }
    }

    // MARK: Actions

    /// ↩: the file in its app, at the page or moment that matched when the app can be told where.
    func openSelected() {
        guard let row = selectedRow else { return }
        engine.open(row)
        hide()
    }

    /// Opens a folded near-duplicate sibling path, records it for usage boosting, and hides the panel.
    func open(path: String, isCode: Bool = false) {
        engine.open(path: path, isCode: isCode)
        hide()
    }

    func revealSelected() {
        guard let row = selectedRow else { return }
        NSWorkspace.shared.activateFileViewerSelecting([row.url])
        hide()
    }

    func copySelected() {
        guard let row = selectedRow else { return }
        pasteboard.clearContents()
        // As a file, like ⌘C in Finder: paste into a folder, a chat or a mail.
        pasteboard.writeObjects([row.url as NSURL])
        flash("Copied \(row.name)")
    }

    /// The search window, with this query (and only one kind, if given): for a bigger look.
    func openInWindow(_ kind: ResultGroupKind? = nil) {
        let text = query
        hide()
        app.showSearchWindow(query: text, kind: kind)
    }

    /// No folders yet: hide, and open where they're chosen.
    func chooseFolders() {
        hide()
        app.chooseFolders()
    }

    /// "code:" without code search: hide, and open where code folders are chosen.
    func setUpCodeSearch() {
        hide()
        app.chooseCodeFolders()
    }

    /// An example from the code hint, as if typed.
    func tryExample(_ text: String) {
        query = text
    }

    /// Esc: hide, and give the keyboard back to the app you came from (at once: the fade doesn't hold it).
    private func dismiss() {
        // Hiding the app gives the keyboard back at once; the panel is left out of it so that it can still fade. So are
        // the app's windows: brought back by the panel's next activation, they'd take macOS to their Space.
        window?.canHide = false
        let windows = NSApp.windows.filter { $0 !== window && $0.canHide && $0.isVisible }
        windows.forEach { $0.canHide = false }
        hide()
        NSApp.hide(nil)
        windows.forEach { $0.canHide = true }
    }

    private func flash(_ text: String) {
        note = text
        noteTask?.cancel()
        noteTask = Task {
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            note = nil
        }
    }

    // MARK: Quick Look

    func toggleQuickLook() {
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible {
            panel.orderOut(nil)
        } else if selectedRow != nil, let panel = QLPreviewPanel.shared() {
            updateQuickLook()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    /// Quick Look shows the selected result at its page or moment.
    private func updateQuickLook() {
        window?.previewURL = selectedRow?.url
        QLPreviewPanel.shared().reloadData()
        QuickLookMoment.show(selectedRow, in: QLPreviewPanel.shared())
    }

    // MARK: Window

    private func makeWindow() -> SearchPanelWindow {
        let window = SearchPanelWindow()
        let hosting = NSHostingView(rootView: SearchPanelView(controller: self))
        hosting.sizingOptions = []
        window.contentView = Self.background(containing: hosting)
        self.window = window
        return window
    }

    private var desiredHeight: CGFloat {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Self.fieldHeight : Self.expandedHeight
    }

    /// Centered on the screen with the pointer, a little above the middle, like Spotlight.
    private func placeWindow(_ window: NSWindow) {
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let top = area.maxY - area.height * 0.16
        let height = desiredHeight
        window.setFrame(NSRect(x: area.midX - Self.width / 2, y: top - height, width: Self.width, height: height),
                        display: true)
    }

    /// Grows or shrinks downward, keeping the search field where it is.
    private func resizeWindow() {
        guard window != nil else { return }
        // Not in the middle of a SwiftUI update: resizing from inside one sizes the view wrong.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            let height = self.desiredHeight
            guard abs(window.frame.height - height) > 0.5 else { return }
            var frame = window.frame
            frame.origin.y += frame.height - height
            frame.size.height = height
            window.setFrame(frame, display: true)
        }
    }

    /// Glass (or vibrancy before macOS 26) behind the SwiftUI content. The content sits beside the glass rather than
    /// inside it, since NSGlassEffectView resizes its contentView itself.
    private static func background(containing content: NSView) -> NSView {
        let radius: CGFloat = 18
        let backdrop: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = radius
            backdrop = glass
        } else {
            let effect = NSVisualEffectView()
            effect.material = .popover
            effect.state = .active
            effect.blendingMode = .behindWindow
            effect.wantsLayer = true
            effect.layer?.cornerRadius = radius
            effect.layer?.masksToBounds = true
            backdrop = effect
        }
        let container = NSView()
        for view in [backdrop, content] {
            view.frame = container.bounds
            view.autoresizingMask = [.width, .height]
            container.addSubview(view)
        }
        return container
    }

    /// Draws the panel into a PNG (see `Snapshot`); the glass doesn't draw that way, so it's on the window color.
    func snapshot(to url: URL) throws {
        try Snapshot.write(window, to: url, cornerRadius: 18)
    }
}

/// The floating panel. Unlike most floating panels it becomes key, because you type into it.
final class SearchPanelWindow: NSPanel, QLPreviewPanelDataSource {
    /// What Space / ⌘Y previews.
    var previewURL: URL?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: SearchPanelController.width,
                                       height: SearchPanelController.fieldHeight),
                   styleMask: [.borderless, .fullSizeContentView], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false   // the controller hides it, and also tidies up
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    // Quick Look asks the responder chain who controls it; the panel does. (These come from a nonisolated NSObject
    // category; Quick Look calls them on the main thread.)
    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = self
            // Above the floating search panel.
            panel.level = NSWindow.Level(rawValue: level.rawValue + 1)
        }
    }

    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        previewURL as NSURL?
    }
}
