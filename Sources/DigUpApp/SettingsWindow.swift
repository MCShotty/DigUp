import AppKit
import DigUpKit
import Observation
import SwiftUI

enum SettingsTab: String, CaseIterable {
    case general, folders, code, storage

    var title: String {
        switch self {
        case .general: "General"
        case .folders: "Folders"
        case .code: "Code"
        case .storage: "Storage"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .folders: "folder"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .storage: "internaldrive"
        }
    }
}

/// Settings, the way Mac apps lay them out: a toolbar of tabs, and the window sized to each one. Folders is also where
/// the index shows how far along it is, folder by folder.
final class SettingsWindowController: NSObject, NSWindowDelegate {
    let state: SettingsState
    /// Folders → Add Folders…, opened as a non-modal window so picking folders never nests sheets.
    let addSheet: AddFoldersController
    /// Code → Add Folders… (code search's folders), opened as a non-modal window.
    let codeSheet: AddFoldersController
    private unowned let app: AppController
    private var window: NSWindow?
    private var tabs: SettingsTabController?

    init(app: AppController) {
        self.app = app
        state = SettingsState(app: app)
        addSheet = AddFoldersController(app: app)
        codeSheet = AddFoldersController(app: app, code: true)
        super.init()
        state.addFolders = { [weak self] in self?.addFolders() }
        state.addCodeFolders = { [weak self] in self?.addCodeFolders() }
        for sheet in [addSheet, codeSheet] {
            sheet.onAdded = { [weak self] in
                guard let self else { return }
                Task { await self.state.refresh() }
            }
        }
    }

    /// Opens Add Folders on the Folders tab.
    func addFolders() {
        addSheet.begin(on: window)
    }

    /// Opens Add Code Folders on the Code tab.
    func addCodeFolders() {
        codeSheet.begin(on: window)
    }

    var isVisible: Bool { window?.isVisible == true }

    func show(_ tab: SettingsTab = .general) {
        let window = self.window ?? makeWindow()
        tabs?.selectedTabViewItemIndex = SettingsTab.allCases.firstIndex(of: tab) ?? 0
        state.tab = tab
        Task { await state.refresh() }
        app.present(window)
    }

    var selectedTab: SettingsTab { state.tab }

    private func makeWindow() -> NSWindow {
        let tabs = SettingsTabController()
        tabs.tabStyle = .toolbar
        tabs.transitionOptions = [.allowUserInteraction]
        tabs.onSelect = { [weak self] tab in
            self?.state.tab = tab
        }
        for tab in SettingsTab.allCases {
            let controller = NSHostingController(rootView: SettingsPane(tab: tab, state: state))
            controller.sizingOptions = .preferredContentSize
            controller.title = tab.title   // the window takes the selected tab's title
            let item = NSTabViewItem(viewController: controller)
            item.label = tab.title
            item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
            item.identifier = tab.rawValue
            tabs.addTabViewItem(item)
        }
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        self.tabs = tabs
        self.window = window
        state.hostWindow = { [weak self] in self?.window }
        state.selectTab = { [weak self] tab in
            guard let self else { return }
            self.state.tab = tab
            self.tabs?.selectedTabViewItemIndex = SettingsTab.allCases.firstIndex(of: tab) ?? 0
        }
        return window
    }

    func windowWillClose(_ notification: Notification) {
        addSheet.end()
        codeSheet.end()
        state.cancelRefresh()
        state.hostWindow = { nil }
        window?.contentViewController = nil
        window = nil
        tabs = nil
        app.windowClosed()
    }

    func snapshot(to url: URL) throws {
        try Snapshot.write(window, to: url)
    }
}

/// Tracks user-initiated toolbar tab switches so `SettingsState.tab` stays in sync.
private final class SettingsTabController: NSTabViewController {
    var onSelect: (SettingsTab) -> Void = { _ in }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        if let raw = tabViewItem?.identifier as? String, let tab = SettingsTab(rawValue: raw) {
            onSelect(tab)
        }
    }
}

@Observable
final class SettingsState {
    var tab = SettingsTab.general
    private(set) var summaries: [Engine.RootSummary]?
    private(set) var codeSummaries: [Engine.RootSummary]?
    private(set) var indexSize: Int64 = 0
    private(set) var codeIndexSize: Int64 = 0
    var launchAtLogin = false
    var loginProblem: String?
    var loginNeedsApproval = false
    var checksForUpdates = false
    @ObservationIgnored let app: AppController
    @ObservationIgnored var hostWindow: () -> NSWindow? = { nil }
    @ObservationIgnored var selectTab: (SettingsTab) -> Void = { _ in }
    @ObservationIgnored var addFolders: () -> Void = {}
    @ObservationIgnored var addCodeFolders: () -> Void = {}

    init(app: AppController) {
        self.app = app
    }

    @ObservationIgnored private var lastRefresh = Date.distantPast
    @ObservationIgnored private var refreshPending = false
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshGeneration = 0

    var model: AppModel { app.model }

    func refresh() async {
        refreshGeneration += 1
        let current = refreshGeneration
        lastRefresh = Date()
        launchAtLogin = app.launchesAtLogin
        loginNeedsApproval = app.loginItemRequiresApproval
        if launchAtLogin { loginProblem = nil }
        checksForUpdates = app.updates.automaticallyChecks
        indexSize = app.engine.indexSize
        codeIndexSize = app.engine.codeIndexSize
        let code = await app.engine.rootSummaries(code: true)
        let main = await app.engine.rootSummaries()
        guard current == refreshGeneration else { return }
        codeSummaries = code
        summaries = main
    }

    /// The index changed: refresh the folder counts, at most every 2 s while files are being indexed.
    func statusChanged() {
        guard !refreshPending else { return }
        refreshPending = true
        let wait = max(0, 2 - Date().timeIntervalSince(lastRefresh))
        refreshTask = Task {
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            refreshPending = false
            await refresh()
        }
    }

    func cancelRefresh() {
        refreshGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
        refreshPending = false
    }

    /// Ready to be drawn (debug snapshots wait for this).
    var isLoaded: Bool { summaries != nil }
}

/// One tab's content, at the width every tab shares.
private struct SettingsPane: View {
    let tab: SettingsTab
    let state: SettingsState
    /// The content's own height. The window is that tall up to what its display has room for, and scrolls past it (a
    /// long list of folders ran it off the screen, Add folders… with it).
    @State private var height: CGFloat?
    @State private var screenHeight: CGFloat = NSScreen.main?.visibleFrame.height ?? 800

    var body: some View {
        ScrollView(.vertical) {
            Group {
                switch tab {
                case .general: GeneralSettings(state: state)
                case .folders: FolderSettings(state: state)
                case .code: CodeSettings(state: state)
                case .storage: StorageSettings(state: state)
                }
            }
            .frame(width: LayoutMetrics.contentWidth)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: LayoutMetrics.contentWidth, height: min(height ?? 420, max(300, screenHeight - 140)))
        .background(WindowScreenObserver { height in screenHeight = height })
    }
}

/// Tracks the visible height of the screen holding Settings' window across multi-display moves.
private struct WindowScreenObserver: NSViewRepresentable {
    let onHeight: (CGFloat) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onHeight = onHeight
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.onHeight = onHeight
        view.report()
    }

    final class ObserverView: NSView {
        var onHeight: (CGFloat) -> Void = { _ in }
        nonisolated(unsafe) private var observer: NSObjectProtocol?
        private var lastHeight: CGFloat = 0

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            report()
            guard let window else { return }
            observer = NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification,
                                                              object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.report() }
            }
        }

        func report() {
            let next = window?.screen?.visibleFrame.height ?? NSScreen.main?.visibleFrame.height ?? 800
            guard abs(next - lastHeight) > 0.5 else { return }
            lastHeight = next
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onHeight(next)
            }
        }
    }
}

private struct GeneralSettings: View {
    @Bindable var state: SettingsState

    var body: some View {
        Form {
            Section {
                LabeledContent("Search shortcut") {
                    ShortcutRecorder(combo: state.model.hotkey, apply: { state.app.setHotkey($0) },
                                     listening: { state.app.hotkeyRecording($0) }, capSize: Typography.bodySize)
                }
            }
            Section {
                SettingToggleRow(title: "Open DigUp when you log in",
                                 detail: state.loginProblem,
                                 detailIsError: state.loginProblem != nil,
                                 isOn: Binding(get: { state.launchAtLogin }, set: { on in
                                     state.loginProblem = state.app.setLaunchAtLogin(on)
                                     state.loginNeedsApproval = state.app.loginItemRequiresApproval
                                     state.launchAtLogin = state.app.launchesAtLogin
                                 }),
                                 inForm: true)
                if state.loginNeedsApproval {
                    HStack {
                        Spacer()
                        Button("Open Login Items…") { state.app.openLoginItemsSettings() }
                            .controlSize(.small)
                    }
                }
            }
            Section {
                SettingToggleRow(title: "Check for updates automatically",
                                 isOn: Binding(get: { state.checksForUpdates }, set: { on in
                                     state.app.updates.automaticallyChecks = on
                                     state.checksForUpdates = on
                                 }),
                                 inForm: true)
                LabeledContent {
                    Button("Check for updates") { state.app.updates.checkNow() }
                        .disabled(!state.model.canCheckForUpdates)
                } label: {
                    Text(state.model.updateAvailable.map { "DigUp \($0) is available" }
                         ?? "DigUp \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                        .monospacedDigit()
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }
}

private struct FolderSettings: View {
    @Bindable var state: SettingsState
    @State private var removing: Engine.RootSummary?

    var body: some View {
        Form {
            Section {
                IndexProgress(model: state.model) { state.app.engine.setPaused(!state.model.status.paused) }
            }
            Section {
                if let summaries = state.summaries {
                    if summaries.isEmpty {
                        Text("No folders yet. Add folders for DigUp to search.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(summaries) { summary in
                        FolderStatusRow(summary: summary,
                                        remove: { removing = summary },
                                        loadFailed: { await state.app.engine.failedFiles(under: summary.path, code: false) })
                    }
                } else {
                    FolderRowSkeleton()
                    FolderRowSkeleton()
                }
            } header: {
                Text("Folders to search")
            } footer: {
                HStack {
                    Button(action: state.addFolders) {
                        Label("Add folders…", systemImage: "plus")
                    }
                    Spacer()
                }
            }
            Section {
                ForEach(state.model.settings.excludedFolders, id: \.path) { folder in
                    SkippedFolderRow(path: folder.path, help: "Search this folder again",
                                     iconSide: 20, iconSlotWidth: 32, spacing: 12) {
                        state.app.setExcluded(state.model.settings.excludedFolders.filter { $0 != folder })
                    }
                }
                if state.model.settings.excludedFolders.isEmpty {
                    Text("None. Code projects, apps, and caches are skipped automatically.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Skip these folders")
            } footer: {
                HStack {
                    Button {
                        state.app.pickFolders(for: state.hostWindow(), prompt: "Skip folders") { folders in
                            guard !folders.isEmpty else { return }
                            state.app.setExcluded(state.model.settings.excludedFolders
                                + folders.filter { !state.model.settings.excludedFolders.contains($0) })
                        }
                    } label: {
                        Label("Skip a folder…", systemImage: "plus")
                    }
                    Spacer()
                }
            }
            Section {
                TypeExclusions(types: state.model.settings.excludedTypes) { state.app.setExcludedTypes($0) }
            } header: {
                Text("Skip these file types")
            } footer: {
                Text("Indexes images, PDFs, documents, audio, and video. Code, hidden folders, private keys, and passwords are always skipped.")
                    .font(Typography.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                SettingToggleRow(title: AppSettings.batteryTitle,
                                 detail: AppSettings.batteryDetail,
                                 isOn: Binding(get: { state.model.settings.indexOnBattery },
                                               set: { state.app.setIndexOnBattery($0) }),
                                 inForm: true)
                SettingToggleRow(title: "Index only at set hours",
                                 detail: "Search stays available at all times.",
                                 isOn: Binding(get: { state.model.settings.indexHoursOn }, set: { on in
                                     state.app.setIndexHours(on: on, hours: state.model.settings.indexHours)
                                 }),
                                 inForm: true)
                if state.model.settings.indexHoursOn {
                    LabeledContent("From") {
                        HStack(spacing: 6) {
                            DatePicker("From", selection: time(\.start), displayedComponents: .hourAndMinute)
                                .labelsHidden()
                            Text("to")
                            DatePicker("To", selection: time(\.end), displayedComponents: .hourAndMinute)
                                .labelsHidden()
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .onChange(of: state.model.status) { state.statusChanged() }
        .confirmationDialog(removalTitle,
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { target in
            Button("Remove folder", role: .destructive) {
                state.app.removeFolder(URL(fileURLWithPath: target.path))
                Task { await state.refresh() }
            }
        } message: { target in
            Text("Its \(target.files.formatted()) files leave the index. Adding it back later indexes them again.")
        }
    }

    private var removalTitle: String {
        "Stop searching “\(removing.map { ($0.path as NSString).lastPathComponent } ?? "")”?"
    }

    /// One end of the set hours, as a time of day for a date picker.
    private func time(_ end: KeyPath<IndexHours, Int>) -> Binding<Date> {
        Binding(get: {
            let minute = state.model.settings.indexHours[keyPath: end]
            return Calendar.current.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: Date()) ?? Date()
        }, set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            let hours = state.model.settings.indexHours
            state.app.setIndexHours(on: true, hours: end == \IndexHours.start ? IndexHours(start: minute, end: hours.end)
                                                                              : IndexHours(start: hours.start, end: minute))
        })
    }
}

/// File types typed as "heic, txt": applied on Return, focus loss, or disappearing.
private struct TypeExclusions: View {
    let types: [String]
    let apply: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("File types", text: $text, prompt: Text("e.g. heic, txt"))
            .labelsHidden()
            .focused($focused)
            .onSubmit { apply(text) }
            .onChange(of: focused) { _, now in if !now { apply(text) } }
            .onAppear { text = types.joined(separator: ", ") }
            .onDisappear { apply(text) }
            .onChange(of: types) { _, now in text = now.joined(separator: ", ") }
    }
}

/// What the index is doing, with Pause indexing / Resume indexing.
private struct IndexProgress: View {
    let model: AppModel
    let togglePause: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    if model.hasError {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Brand.warningText)
                    }
                    Text(model.statusLine).font(Typography.bodySemibold.monospacedDigit())
                }
                if let progress = model.progress {
                    ProgressView(value: progress).controlSize(.small)
                }
                Text(detail)
                    .font(Typography.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.hasAnyFolders {
                Button(model.status.paused ? "Resume indexing" : "Pause indexing", action: togglePause)
            }
        }
    }

    /// "357 of 365 files searchable, 8 waiting, 2 long files to finish"
    private var detail: String {
        let status = model.status
        var parts = ["\(status.searchable.formatted()) of \(status.files.formatted()) files searchable"]
        if status.pending > 0 { parts.append("\(status.pending.formatted()) waiting") }
        if status.unfinished > 0 {
            parts.append("\(status.unfinished.formatted()) long \(status.unfinished == 1 ? "file" : "files") to finish")
        }
        if model.download.isActive { parts.append("model \(model.download.progressText)") }
        return parts.joined(separator: ", ")
    }
}

private struct FolderStatusRow: View {
    let summary: Engine.RootSummary
    let remove: () -> Void
    var loadFailed: (() async -> [Engine.FailedFile])? = nil
    @State private var showingReasons = false
    @State private var failedFiles: [Engine.FailedFile] = []
    @State private var loadedFailed = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(nsImage: FileIcons.icon(forPath: summary.missing ? "/Volumes" : summary.path))
                .resizable()
                .frame(width: 32, height: 32)
                .opacity(summary.missing ? 0.5 : 1)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text((summary.path as NSString).lastPathComponent).font(Typography.bodySemibold)
                    if summary.missing || summary.unreadable {
                        Text(summary.missing ? "Not connected" : "No access")
                            .font(Typography.captionSemibold)
                            .foregroundStyle(Brand.warningText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Brand.warningBackground))
                    }
                    if summary.unreadable {
                        Button("Allow in Settings…", action: openFolderPrivacySettings)
                            .buttonStyle(.link)
                            .font(Typography.caption)
                    }
                }
                Text(tildePath(summary.path))
                    .font(Typography.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !summary.kinds.isEmpty {
                    KindCounts(counts: summary.kinds).padding(.top, 1)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(summary.missing ? "Disconnected (index kept)"
                     : summary.unreadable ? "No access (index kept)"
                     : "\(summary.indexed.formatted()) of \(summary.files.formatted()) indexed")
                    .font(Typography.captionMedium.monospacedDigit())
                if !states.isEmpty {
                    if reasons.isEmpty && summary.failed == 0 {
                        Text(states)
                            .font(Typography.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Button { showingReasons.toggle() } label: {
                            HStack(spacing: 3) {
                                Text(states)
                                Image(systemName: "info.circle")
                            }
                            .font(Typography.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .rowHover(cornerRadius: 5)
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, -5)
                        .help("Why some files aren't searchable")
                        .popover(isPresented: $showingReasons, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 6) {
                                if !reasons.isEmpty {
                                    VStack(alignment: .leading, spacing: 4) {
                                        ForEach(reasons, id: \.self) { Text($0) }
                                    }
                                }
                                if summary.failed > 0 {
                                    if !reasons.isEmpty { Divider().padding(.vertical, 2) }
                                    Text("Couldn't be read")
                                        .font(Typography.captionSemibold)
                                        .foregroundStyle(.secondary)
                                    if !loadedFailed {
                                        VStack(alignment: .leading, spacing: 6) {
                                            SkeletonBar(width: 180, height: 11)
                                            SkeletonBar(width: 220, height: 10)
                                            SkeletonBar(width: 160, height: 11)
                                        }
                                        .padding(.vertical, 4)
                                    } else if failedFiles.isEmpty {
                                        Text("\(summary.failed.formatted()) \(summary.failed == 1 ? "file" : "files") couldn't be read. Check that files aren't damaged or encrypted.")
                                            .foregroundStyle(.secondary)
                                    } else {
                                        ScrollView {
                                            VStack(alignment: .leading, spacing: 4) {
                                                ForEach(failedFiles) { item in
                                                    Button {
                                                        NSWorkspace.shared.activateFileViewerSelecting([
                                                            URL(fileURLWithPath: item.path),
                                                        ])
                                                    } label: {
                                                        VStack(alignment: .leading, spacing: 1) {
                                                            Text((item.path as NSString).lastPathComponent)
                                                                .font(Typography.captionMedium)
                                                                .foregroundStyle(.primary)
                                                                .lineLimit(1)
                                                                .truncationMode(.middle)
                                                            if let detail = item.detail, !detail.isEmpty {
                                                                Text(detail)
                                                                    .font(Typography.caption.monospacedDigit())
                                                                    .foregroundStyle(.secondary)
                                                                    .lineLimit(2)
                                                            }
                                                        }
                                                        .frame(maxWidth: .infinity, alignment: .leading)
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 4)
                                                        .rowHover(cornerRadius: 6)
                                                    }
                                                    .buttonStyle(.plain)
                                                    .help("Show \(tildePath(item.path)) in Finder")
                                                }
                                            }
                                            .padding(.trailing, 10)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .frame(maxHeight: 220)
                                        Text("Click a file to show it in Finder.")
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                            }
                            .font(Typography.caption.monospacedDigit())
                            .padding(12)
                            .frame(maxWidth: 360, alignment: .leading)
                            .task(id: summary.failed) {
                                failedFiles = []
                                guard summary.failed > 0, let loadFailed else {
                                    loadedFailed = true
                                    return
                                }
                                loadedFailed = false
                                let items = await loadFailed()
                                guard !Task.isCancelled else { return }
                                failedFiles = items
                                loadedFailed = true
                            }
                        }
                    }
                }
            }
            RemoveIconButton(help: "Stop searching this folder",
                             accessibilityLabel: "Remove \((summary.path as NSString).lastPathComponent)",
                             action: remove)
        }
        .padding(.vertical, 2)
    }

    private var states: String {
        [summary.pending > 0 ? "\(summary.pending.formatted()) waiting" : nil,
         summary.unfinished > 0
            ? "\(summary.unfinished.formatted()) long \(summary.unfinished == 1 ? "file" : "files") to finish" : nil,
         summary.skipped > 0 ? "\(summary.skipped.formatted()) skipped" : nil,
         summary.failed > 0 ? "\(summary.failed.formatted()) couldn't be read" : nil,
         summary.leftOutCount > 0 ? "\(summary.leftOutCount.formatted()) not read" : nil].compactMap { $0 }
            .joined(separator: ", ")
    }

    /// One line per reason: what the crawl never queued from this folder, then what was skipped once read.
    private var reasons: [String] {
        let crawl: [String: String] = [
            "other type": "of types DigUp doesn't read",
            "app or bundle": "inside apps",
            "Photos library": "in a Photos library (its photos aren't read yet)",
            "link or special file": "shortcuts or special files",
            "in the cloud, not downloaded": "only in the cloud, not downloaded",
            "inside a code project": "inside code projects, where only screenshots count",
            "dataset": "in folders that look like datasets",
            "code or data file": "code or data files",
            "excluded type": "of the file types you skip",
            "key or password file": "private keys or password files",
            "copy-protected": "copy-protected files",
        ]
        let leftOut = summary.leftOut.sorted { $0.value > $1.value }.map { reason, count in
            reason.hasPrefix("folders ") ? "\(count.formatted()) folders weren't opened (\(reason.dropFirst(8)))"
                : "\(count.formatted()) \(crawl[reason] ?? reason)"
        }
        let skipped = summary.skippedReasons.sorted { $0.value > $1.value }.map { "\($1.formatted()) skipped: \($0)" }
        return leftOut + skipped
    }
}

private struct StorageSettings: View {
    let state: SettingsState
    @State private var copiedLinks = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                LabeledContent("Search model") {
                    Text(bytes(ModelFiles.totalBytes)).monospacedDigit()
                }
                LabeledContent("Status") {
                    HStack(spacing: 8) {
                        Text(state.model.download.isReady ? "Downloaded" : state.model.download.progressText)
                            .monospacedDigit()
                        switch state.model.download.phase {
                        case .needed, .failed:
                            Button("Download model") { state.model.download.start() }.controlSize(.small)
                            Button("Select model files…") { state.model.download.chooseFiles(for: state.hostWindow()) }
                                .controlSize(.small)
                        default:
                            EmptyView()
                        }
                    }
                }
                LabeledContent("Location") {
                    PathButton(url: state.model.settings.modelsDirectory)
                }
            } header: {
                Text("Model")
            } footer: {
                if !state.model.download.isReady {
                    HStack(alignment: .firstTextBaseline) {
                        Text("On restricted networks, download the model files elsewhere and select them here.")
                            .font(Typography.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(copiedLinks ? "Copied links" : "Copy download links") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(ModelDownload.links, forType: .string)
                            copiedLinks = true
                            copyResetTask?.cancel()
                            copyResetTask = Task {
                                try? await Task.sleep(for: .seconds(1.6))
                                guard !Task.isCancelled else { return }
                                copiedLinks = false
                            }
                        }
                        .controlSize(.small)
                        .help("Copy download links for both model files")
                    }
                }
            }
            Section("Index") {
                LabeledContent("Size on disk") {
                    Text(bytes(state.indexSize)).monospacedDigit()
                }
                if state.model.hasCode {
                    LabeledContent("Code index") {
                        Text(bytes(state.codeIndexSize)).monospacedDigit()
                    }
                }
                LabeledContent("Location") {
                    PathButton(url: state.model.settings.indexDirectory)
                }
            }
            Section("Privacy") {
                Text("Indexing and search run locally on this Mac. Network access is used only for the initial model download and optional update checks.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Text("DigUp \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""), "
                     + "EmbeddingGemma 2 by Google (Apache 2.0), llama.cpp (MIT).")
                    .font(Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .onDisappear { copyResetTask?.cancel() }
    }
}

/// Code search: its folders and how far along their index is, the editor results open in, and turning it off.
private struct CodeSettings: View {
    private enum CodeDialog: Identifiable {
        case turnOff
        case remove(Engine.RootSummary)

        var id: String {
            switch self {
            case .turnOff: "turnOff"
            case .remove(let summary): summary.path
            }
        }
    }

    @Bindable var state: SettingsState
    @State private var dialog: CodeDialog?

    var body: some View {
        Form {
            if state.model.hasCode {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(state.model.codeStatusLine).font(Typography.bodyMedium.monospacedDigit())
                            if let indexing = state.model.status.code.indexing, indexing.total > 0 {
                                ProgressView(value: Double(indexing.done) / Double(indexing.total)).controlSize(.small)
                            }
                        }
                        Spacer()
                        Text(bytes(state.codeIndexSize))
                            .font(Typography.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                if let codeSummaries = state.codeSummaries {
                    if codeSummaries.isEmpty {
                        Text("No code folders yet. Add project folders to search code with code:.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(codeSummaries) { summary in
                        FolderStatusRow(summary: summary,
                                        remove: { dialog = .remove(summary) },
                                        loadFailed: { await state.app.engine.failedFiles(under: summary.path, code: true) })
                    }
                } else {
                    FolderRowSkeleton()
                }
            } header: {
                Text("Code folders")
            } footer: {
                HStack {
                    Button(action: state.addCodeFolders) {
                        Label(state.model.hasCode ? "Add folders…" : "Choose code folders…", systemImage: "plus")
                    }
                    Spacer()
                }
            }
            if state.model.hasCode {
                Section {
                    ForEach(state.model.settings.codeExcluded, id: \.path) { folder in
                        SkippedFolderRow(path: folder.path, help: "Search this folder's code again",
                                         iconSide: 20, iconSlotWidth: 32, spacing: 12) {
                            state.app.applyCodeFolders(state.model.settings.codeRoots,
                                                       excluded: state.model.settings.codeExcluded.filter { $0 != folder })
                        }
                    }
                    if state.model.settings.codeExcluded.isEmpty {
                        Text("None. Gitignored, vendored, and generated code are skipped automatically.")
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Skip these folders")
                } footer: {
                    HStack {
                        Button {
                            state.app.pickFolders(for: state.hostWindow(), prompt: "Skip folders") { folders in
                                guard !folders.isEmpty else { return }
                                let excluded = state.model.settings.codeExcluded
                                state.app.applyCodeFolders(state.model.settings.codeRoots,
                                                           excluded: excluded + folders.filter { !excluded.contains($0) })
                            }
                        } label: {
                            Label("Skip a folder…", systemImage: "plus")
                        }
                        Spacer()
                    }
                }
            }
            Section {
                CodeEditorPicker(selectedID: state.model.settings.codeEditor, inForm: true) {
                    state.app.setCodeEditor($0)
                }
            } footer: {
                Text("Opens results at the matching line.")
                    .font(Typography.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                Text("Skips gitignored, vendored, generated, data, and secret files.")
                    .font(Typography.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if state.model.hasCode {
                    HStack {
                        Spacer()
                        Button("Turn off code search…", role: .destructive) { dialog = .turnOff }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .onChange(of: state.model.status) { state.statusChanged() }
        .confirmationDialog(dialogTitle,
                            isPresented: Binding(get: { dialog != nil }, set: { if !$0 { dialog = nil } }),
                            presenting: dialog) { item in
            switch item {
            case .turnOff:
                Button("Delete code index", role: .destructive) {
                    state.app.applyCodeFolders([], excluded: [])
                    Task { await state.refresh() }
                }
            case .remove(let target):
                Button("Remove code folder", role: .destructive) {
                    state.app.removeCodeFolder(URL(fileURLWithPath: target.path))
                    Task { await state.refresh() }
                }
            }
        } message: { item in
            switch item {
            case .turnOff:
                Text("The code index (\(bytes(state.codeIndexSize))) is deleted. Turning it on again re-indexes your code.")
            case .remove(let target):
                Text("Its \(target.files.formatted()) code files leave the code index.")
            }
        }
    }

    private var dialogTitle: String {
        switch dialog {
        case .turnOff:
            return "Turn off code search?"
        case .remove(let target):
            return "Stop searching code in “\((target.path as NSString).lastPathComponent)”?"
        case nil:
            return ""
        }
    }
}

/// "~/Library/…/Models" that shows the folder in Finder.
private struct PathButton: View {
    let url: URL

    var body: some View {
        Button {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } label: {
            HStack(spacing: 4) {
                Text(tildePath(url.path)).lineLimit(1).truncationMode(.middle)
                Image(systemName: "folder").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .rowHover(cornerRadius: 6)
        }
        .buttonStyle(.plain)
        .padding(.trailing, -5)
        .help("Show in Finder")
    }
}
