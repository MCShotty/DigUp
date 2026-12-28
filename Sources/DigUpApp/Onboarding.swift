import AppKit
import DigUpKit
import Observation
import SwiftUI

/// First launch, in four steps: what DigUp does, which folders to search (with how long the first pass takes), the
/// hotkey (try it), and done; a fifth, code search, when there are folders with code on the Mac (it stays off unless
/// you turn it on there). The model downloads from Choose Folders on, shown at the bottom of every later step while
/// active or failed, and the chosen folders start indexing as soon as you continue past them.
final class OnboardingController: NSObject, NSWindowDelegate {
    let state: OnboardingState
    private unowned let app: AppController
    private var window: NSWindow?

    init(app: AppController) {
        self.app = app
        state = OnboardingState(app: app)
    }

    var isVisible: Bool { window?.isVisible == true }

    func show() {
        let window = self.window ?? makeWindow()
        app.present(window)
    }

    func close() {
        window?.close()
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: OnboardingView.size.width,
                                                  height: OnboardingView.size.height),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.title = "Welcome to DigUp"
        window.isReleasedWhenClosed = false
        window.delegate = self
        state.close = { [weak self] in self?.close() }
        state.hostWindow = { [weak self] in self?.window }
        window.contentView = NSHostingView(rootView: OnboardingView(state: state))
        window.center()
        self.window = window
        return window
    }

    func windowWillClose(_ notification: Notification) {
        state.leaving()
        state.hostWindow = { nil }
        window?.contentView = nil
        window = nil
        app.onboardingClosed()
    }

    func snapshot(to url: URL) throws {
        try Snapshot.write(window, to: url)
    }
}

@Observable
final class OnboardingState {
    enum Step: Int, CaseIterable {
        case welcome, folders, code, shortcut, ready
    }

    private(set) var step = Step.welcome
    /// The folders to search, with their estimates and subfolders; applied on Start Indexing.
    let folders: FolderChoices
    /// Code search's folders, offered when the Mac has folders with code (`CodeFolders`); applied when `searchCode` is on.
    private(set) var codeFolders: FolderChoices
    private(set) var codeCandidatesLoaded = false
    private(set) var advancing = false
    var searchCode = false {
        didSet { if searchCode { codeFolders.startEstimates() } }
    }
    /// You pressed the hotkey on the shortcut step.
    private(set) var hotkeyWorked = false
    var launchAtLogin: Bool
    private(set) var loginProblem: String?
    private(set) var loginNeedsApproval = false
    var indexOnBattery: Bool
    /// File types to skip as typed ("heic, txt"): applied on Return, focus loss, and continuing.
    var skippedTypesText: String
    @ObservationIgnored let app: AppController
    @ObservationIgnored var close: () -> Void = {}
    @ObservationIgnored var hostWindow: () -> NSWindow? = { nil }
    @ObservationIgnored private var codeScanGeneration = 0
    @ObservationIgnored private var userEditedCodeFolders = false

    init(app: AppController) {
        self.app = app
        let settings = app.model.settings
        let candidates = Self.candidates()
        let chosen = settings.roots
        let selection = FolderSelection(chosen: (chosen.isEmpty ? candidates : chosen).map(\.path),
                                        skipped: settings.excludedFolders.map(\.path))
        // A chosen subfolder of a folder listed shows in that folder's list, not as a folder of its own.
        let others = chosen.filter { root in
            !candidates.contains { $0.path == root.path || $0.path == FolderSelection.parent(root.path) }
        }
        folders = FolderChoices(rows: candidates + others, selection: selection, types: settings.excludedTypes)
        // Explicit -codeLocations override is an instant string parse (no disk crawl); real discovery runs off-MainActor.
        if UserDefaults.standard.string(forKey: "codeLocations") != nil {
            let codeCandidates = CodeFolders.candidates(searched: settings.roots)
            codeFolders = FolderChoices(rows: codeCandidates,
                                        selection: FolderSelection(chosen: settings.codeRoots.isEmpty
                                                                       ? codeCandidates.map(\.path)
                                                                       : settings.codeRoots.map(\.path)),
                                        types: [], code: true)
            codeCandidatesLoaded = true
        } else {
            codeFolders = FolderChoices(rows: settings.codeRoots,
                                        selection: FolderSelection(chosen: settings.codeRoots.map(\.path)),
                                        types: [], code: true)
            codeCandidatesLoaded = false
        }
        searchCode = !settings.codeRoots.isEmpty
        launchAtLogin = app.launchesAtLogin || app.suggestsLaunchAtLogin
        indexOnBattery = settings.indexOnBattery
        skippedTypesText = settings.excludedTypes.joined(separator: ", ")
        if !codeCandidatesLoaded {
            let initialRoots = settings.roots
            Task { [weak self] in
                await self?.refreshCodeCandidates(searched: initialRoots)
            }
        }
    }

    var model: AppModel { app.model }
    var download: ModelDownload { app.download }

    /// The steps this Mac gets: code search's only when there's code to offer.
    var steps: [Step] {
        Step.allCases.filter { $0 != .code || !codeFolders.rows.isEmpty }
    }

    /// Scans for code folders off the MainActor, including repos under newly chosen Documents/Desktop roots.
    func refreshCodeCandidates(searched roots: [URL]) async {
        codeScanGeneration += 1
        let current = codeScanGeneration
        let found = await Task.detached(priority: .userInitiated) {
            CodeFolders.candidates(searched: roots)
        }.value
        guard current == codeScanGeneration else { return }
        let existingCodeRoots = model.settings.codeRoots
        if !userEditedCodeFolders {
            let mergedRows = found + existingCodeRoots.filter { root in !found.contains { $0.path == root.path } }
            if codeFolders.rows.map(\.path) != mergedRows.map(\.path) {
                let chosen = existingCodeRoots.isEmpty ? mergedRows.map(\.path) : existingCodeRoots.map(\.path)
                codeFolders = FolderChoices(rows: mergedRows, selection: FolderSelection(chosen: chosen),
                                            types: [], code: true)
                if searchCode { codeFolders.startEstimates() }
            }
        } else {
            let novel = found.filter { folder in !codeFolders.rows.contains { $0.path == folder.path } }
            if !novel.isEmpty { codeFolders.add(novel) }
        }
        codeCandidatesLoaded = true
    }

    /// The folders it offers: the usual home folders that exist, or `-onboardingLocations a:b:c` (tests point it at
    /// the testbed, never at real folders).
    static func candidates() -> [URL] {
        if let list = UserDefaults.standard.string(forKey: "onboardingLocations") {
            return list.split(separator: ":").map { AppSettings.folderURL(String($0)) }
        }
        // A dev or test run (its own defaults suite) never offers, and so never estimates, the real home folders.
        if UserDefaults.standard.string(forKey: "defaultsSuite") != nil {
            log("onboarding: no -onboardingLocations in a dev run, so no folders are offered")
            return []
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ["Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music"]
            .map { AppSettings.folderURL(home.appendingPathComponent($0).path) }
            .filter(AppSettings.isFolder)
    }

    // MARK: Steps

    func next() {
        switch step {
        case .welcome:
            download.start()   // the go-ahead for the one download
            go(to: .folders)
        case .folders:
            guard !advancing else { return }
            // Indexing starts now (file names first; meaning once the model is in), while you set up the rest.
            folders.setTypes(skippedTypesText)
            app.applyFolders(folders.roots, excluded: folders.skipped, types: folders.types)
            advancing = true
            let chosenRoots = folders.roots
            Task { [weak self] in
                guard let self else { return }
                await self.refreshCodeCandidates(searched: chosenRoots)
                self.advancing = false
                guard self.step == .folders else { return }
                self.go(to: self.steps.contains(.code) ? .code : .shortcut)
            }
        case .code:
            if searchCode, !codeFolders.roots.isEmpty {
                app.applyCodeFolders(codeFolders.roots, excluded: codeFolders.skipped)
            } else if model.hasCode {
                app.applyCodeFolders([], excluded: [])
            }
            go(to: .shortcut)
        case .shortcut:
            go(to: .ready)
        case .ready:
            finish()
        }
    }

    func setHotkey(_ combo: KeyCombo) -> String? {
        let problem = app.setHotkey(combo)
        if problem == nil { hotkeyWorked = false }
        return problem
    }

    func back() {
        guard let index = steps.firstIndex(of: step), index > 0 else { return }
        go(to: steps[index - 1])
    }

    func go(to step: Step) {
        self.step = step
        app.hotkeyTester = step == .shortcut ? { [weak self] in self?.hotkeyWorked = true } : nil
        if step == .folders { folders.startEstimates() }
        if step == .code, searchCode { codeFolders.startEstimates() }
    }

    func finish() {
        if indexOnBattery != model.settings.indexOnBattery { app.setIndexOnBattery(indexOnBattery) }
        if launchAtLogin != app.launchesAtLogin {
            if let problem = app.setLaunchAtLogin(launchAtLogin) {
                loginProblem = problem
                loginNeedsApproval = app.loginItemRequiresApproval
                launchAtLogin = app.launchesAtLogin
                return
            }
            loginProblem = nil
            loginNeedsApproval = false
        }
        log("onboarding: done (\(model.settings.roots.count) folders, login item \(launchAtLogin ? "on" : "off"))")
        close()
    }

    /// The window is closing (Start Searching or its close button).
    func leaving() {
        app.hotkeyTester = nil
    }

    // MARK: Folders (applied on Start indexing, from the first pass on; Settings has the same for later)

    func addFolders(from window: NSWindow?) {
        app.pickFolders(for: window, prompt: "Add folders") { [weak self] picked in
            guard !picked.isEmpty else { return }
            self?.folders.add(picked)
        }
    }

    func skipFolders(from window: NSWindow?) {
        app.pickFolders(for: window, prompt: "Skip folders") { [weak self] picked in
            guard !picked.isEmpty else { return }
            self?.folders.skip(picked)
        }
    }

    /// The step has what it needs to be drawn (debug snapshots wait for this).
    var isLoaded: Bool {
        if advancing { return false }
        switch step {
        case .folders: return folders.estimatesDone
        case .code: return codeCandidatesLoaded && (!searchCode || codeFolders.estimatesDone)
        default: return true
        }
    }

    func addCodeFolders(from window: NSWindow?) {
        app.pickFolders(for: window, prompt: "Add folders") { [weak self] picked in
            guard !picked.isEmpty else { return }
            self?.userEditedCodeFolders = true
            self?.codeFolders.add(picked)
        }
    }
}

// MARK: Views

struct OnboardingView: View {
    static let size = CGSize(width: 680, height: 600)
    @Bindable var state: OnboardingState

    private var downloadFailed: Bool {
        if case .failed = state.download.phase { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch state.step {
                case .welcome: WelcomeStep()
                case .folders: FoldersStep(state: state)
                case .code: CodeStep(state: state)
                case .shortcut: ShortcutStep(state: state)
                case .ready: ReadyStep(state: state)
                }
            }
            .frame(width: LayoutMetrics.contentWidth)
            .frame(maxHeight: .infinity, alignment: state.step == .welcome ? .center : .top)
            .padding(.top, 46)
            Divider()
            if state.step != .welcome, downloadFailed {
                DownloadStatus(download: state.download, hostWindow: state.hostWindow, banner: true)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Brand.warningBackground)
                Divider()
            }
            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
    }

    private var footer: some View {
        HStack(spacing: 14) {
            StepDots(current: state.steps.firstIndex(of: state.step) ?? 0, count: state.steps.count)
            if state.step != .welcome, !downloadFailed {
                DownloadStatus(download: state.download, hostWindow: state.hostWindow)
            }
            Spacer(minLength: 8)
            if state.step == .folders || (state.step == .code && state.searchCode) {
                Text(state.step == .code ? codeSummary : foldersSummary)
                    .font(Typography.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if state.step != .welcome, state.step != .ready {
                Button("Back") { state.back() }
            }
            Button(continueTitle) { state.next() }
                .keyboardShortcut(.defaultAction)
                .disabled((state.step == .folders && state.folders.roots.isEmpty) || state.advancing)
        }
        .controlSize(.large)
        .padding(.horizontal, 20)
        .frame(height: 64)
    }

    private var continueTitle: String {
        switch state.step {
        case .welcome: "Choose folders"
        case .folders: "Start indexing"
        case .code: state.searchCode && !state.codeFolders.roots.isEmpty ? "Index code" : "Skip code search"
        case .shortcut: "Review settings"
        case .ready: "Start searching"
        }
    }

    private var codeSummary: String {
        guard !state.codeFolders.roots.isEmpty else { return "Select folders with your code" }
        guard state.codeFolders.estimatesDone else { return "Estimating code…" }
        let seconds = state.codeFolders.totalSeconds
        return (seconds < 1 ? "< 1 s" : "about \(roughDuration(seconds))")
            + ", \(roughBytes(state.codeFolders.totalBytes))"
    }

    private var foldersSummary: String {
        guard !state.folders.roots.isEmpty else { return "Choose at least one folder" }
        guard state.folders.estimatesDone else { return "Estimating folders…" }
        let seconds = state.folders.totalSeconds
        return "First pass: " + (seconds < 1 ? "< 1 s" : "about \(roughDuration(seconds))")
    }
}

private struct StepDots: View {
    let current: Int
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<count, id: \.self) { index in
                Circle()
                    .fill(index == current ? Color.primary.opacity(0.55) : Color.primary.opacity(0.15))
                    .frame(width: 6, height: 6)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(current + 1) of \(count)")
    }
}

/// Model download status shown only while actively downloading, verifying, retrying, needed, or failed.
struct DownloadStatus: View {
    let download: ModelDownload
    var hostWindow: () -> NSWindow? = { nil }
    var banner = false

    var body: some View {
        if download.phase != .ready {
            HStack(spacing: 8) {
                switch download.phase {
                case .ready:
                    EmptyView()
                case .failed(let message):
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Brand.warningText)
                    Text(message)
                        .foregroundStyle(.primary)
                        .lineLimit(banner ? 2 : 1)
                        .fixedSize(horizontal: false, vertical: banner)
                    if banner { Spacer(minLength: 8) }
                    Button("Retry download") { download.start() }.controlSize(.small)
                    Button("Select model files…") { download.chooseFiles(for: hostWindow()) }
                        .controlSize(.small)
                        .help("Select the model files if you downloaded them elsewhere.")
                case .needed:
                    Image(systemName: "arrow.down.circle").foregroundStyle(.secondary)
                    Text("Model not downloaded")
                    Button("Download model") { download.start() }.controlSize(.small)
                default:
                    ProgressView(value: download.fraction)
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                    Text("Downloading model (\(download.progressText))")
                        .lineLimit(1)
                }
            }
            .font(Typography.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }
}

private struct WelcomeStep: View {
    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 84, height: 84)
            Text("DigUp")
                .font(Typography.title)
                .padding(.top, 12)
            Text("Search screenshots, documents, audio, and video on this Mac.")
                .font(Typography.body)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            VStack(alignment: .leading, spacing: 14) {
                Feature(symbol: "camera.viewfinder", title: "Screenshots and photos",
                        example: "“that payment error”, “the zebra”, “whiteboard from Tuesday”")
                Feature(symbol: "doc.text", title: "PDFs and documents",
                        example: "“the clause about pets in the lease”, “flight receipt”")
                Feature(symbol: "waveform", title: "Moments inside audio and video",
                        example: "“where they talk about sleep”, “the part with the drums”")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 28)
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "lock.shield")
                    .font(.system(size: Typography.iconMedium))
                    .foregroundStyle(.secondary)
                Text("Indexed and searched on this Mac. Downloads a \(bytes(ModelFiles.totalBytes)) model once.")
                    .font(Typography.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 32)
    }
}

private struct Feature: View {
    let symbol: String
    let title: String
    let example: String

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: Typography.iconMedium, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.06)))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Typography.bodySemibold)
                Text(example).font(Typography.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct StepTitle: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Typography.title)
            Text(subtitle)
                .font(Typography.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct FoldersStep: View {
    @Bindable var state: OnboardingState

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            StepTitle(title: "Folders to search",
                      subtitle: "Open a folder to choose specific subfolders.")
            ScrollView {
                VStack(spacing: 6) {
                    FolderList(choices: state.folders, addTitle: "Add folder…") {
                        state.addFolders(from: state.hostWindow())
                    }
                    SkipChoices(state: state)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .padding(.bottom, 12)
        }
    }
}

/// Folders and file types to leave out, before the first pass reads anything. Folded away unless something is set.
private struct SkipChoices: View {
    @Bindable var state: OnboardingState
    @State private var expanded = false
    @FocusState private var typesFocused: Bool

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(state.folders.selection.effectiveSkips, id: \.self) { folder in
                    SkippedFolderRow(path: folder, help: "Search this folder again", iconSide: 16) {
                        state.folders.unskip(folder)
                    }
                }
                Button {
                    state.skipFolders(from: state.hostWindow())
                } label: {
                    Label("Skip a folder…", systemImage: "plus")
                }
                .controlSize(.small)
                HStack(spacing: 8) {
                    Text("File types")
                    TextField("File types", text: $state.skippedTypesText, prompt: Text("e.g. heic, txt"))
                        .labelsHidden()
                        .controlSize(.small)
                        .focused($typesFocused)
                        .onSubmit { state.folders.setTypes(state.skippedTypesText) }
                        .onChange(of: typesFocused) { _, now in
                            if !now { state.folders.setTypes(state.skippedTypesText) }
                        }
                        .onDisappear { state.folders.setTypes(state.skippedTypesText) }
                }
                .font(Typography.caption)
                Text("Code, private keys, certificates, hidden folders, apps, and caches are always skipped.")
                    .font(Typography.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 8)
        } label: {
            Text("Skip some folders or file types")
                .font(Typography.captionMedium)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 4)
        .onAppear {
            expanded = !state.folders.selection.effectiveSkips.isEmpty || !state.folders.types.isEmpty
        }
    }
}

/// Code search, if you want it: a switch (off until you turn it on), then the folders with code, each opening to its
/// repos with how long indexing them takes and the room their index needs, and the editor results open in.
private struct CodeStep: View {
    @Bindable var state: OnboardingState

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            StepTitle(title: "Code search",
                      subtitle: "Search code separately by behavior or symbol name with code:. You can change this later in Code settings.")
            SettingToggleRow(title: "Search my code", isOn: $state.searchCode)
                .padding(.horizontal, -8)
            if state.searchCode {
                ScrollView {
                    VStack(spacing: 6) {
                        FolderList(choices: state.codeFolders, addTitle: "Add folder…") {
                            state.addCodeFolders(from: state.hostWindow())
                        }
                        CodeFolderNote().padding(.top, 4)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                CodeEditorPicker(selectedID: state.model.settings.codeEditor, inForm: false) {
                    state.app.setCodeEditor($0)
                }
                .padding(.bottom, 12)
            }
            Spacer(minLength: 0)
        }
    }
}

private struct ShortcutStep: View {
    let state: OnboardingState

    var body: some View {
        VStack(spacing: 0) {
            StepTitle(title: "Open DigUp from anywhere",
                      subtitle: "Press the shortcut in any app, describe what you're looking for, and press Return.")
            ShortcutRecorder(combo: state.model.hotkey, apply: { state.setHotkey($0) },
                             listening: { state.app.hotkeyRecording($0) }, capSize: Typography.titleSize)
                .padding(.top, 44)
            Group {
                if state.hotkeyWorked {
                    Label("Shortcut verified", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Brand.success)
                } else if let hotkey = state.model.hotkey {
                    Text("Try it now: press \(hotkey.display).")
                        .foregroundStyle(.secondary)
                }
            }
            .font(Typography.bodyMedium)
            .padding(.top, 18)
        }
    }
}

private struct ReadyStep: View {
    @Bindable var state: OnboardingState

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: Typography.iconLarge))
                .foregroundStyle(Brand.success)
                .padding(.top, 16)
            Text("Indexing started")
                .font(Typography.title)
                .padding(.top, 12)
            Text(progressNote)
                .font(Typography.body.monospacedDigit())
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
            VStack(alignment: .leading, spacing: 6) {
                SettingToggleRow(title: "Open DigUp when you log in",
                                 detail: state.loginProblem,
                                 detailIsError: state.loginProblem != nil,
                                 isOn: $state.launchAtLogin)
                    .padding(.horizontal, -8)
                if state.loginNeedsApproval {
                    Button("Open Login Items…") { state.app.openLoginItemsSettings() }
                        .buttonStyle(.link)
                        .font(Typography.caption)
                        .padding(.bottom, 2)
                }
                Divider()
                SettingToggleRow(title: AppSettings.batteryTitle,
                                 detail: AppSettings.batteryDetail,
                                 isOn: $state.indexOnBattery)
                    .padding(.horizontal, -8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 26)
        }
        .frame(maxWidth: .infinity)
    }

    private var progressNote: String {
        let seconds = state.folders.totalSeconds, later = state.folders.totalLaterSeconds
        let time = seconds > 0 ? " (about \(roughDuration(seconds)) on this Mac)" : ""
        let rest = later >= 30 ? " Long PDFs and documents index their first pages in that pass, and the rest "
            + "afterwards (about \(roughDuration(later)) more)." : ""
        if state.download.isReady {
            return "DigUp is indexing your folders\(time), newest files first. You can search right away as "
                + "results fill in." + rest
        }
        return "DigUp will start indexing your folders\(time) once the model finishes downloading "
            + "(\(state.download.progressText)). Until then, search matches file names." + rest
    }
}
