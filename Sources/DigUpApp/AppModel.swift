import AppKit
import Observation

/// State the menubar, the panel and the windows share. Engine updates arrive on the main thread.
@Observable
final class AppModel {
    var status = EngineStatus()
    var settings: AppSettings
    var hotkey: KeyCombo?
    let download: ModelDownload
    /// A newer DigUp the daily check found ("0.6.1"), until you open it (`Updates`).
    var updateAvailable: String?
    /// Whether Sparkle can currently start an update check (`Updates` publishes via KVO).
    var canCheckForUpdates = false

    init(settings: AppSettings, download: ModelDownload) {
        self.settings = settings
        self.download = download
    }

    var hasFolders: Bool { !settings.roots.isEmpty }
    /// Code search is on (there are code folders).
    var hasCode: Bool { !settings.codeRoots.isEmpty }
    /// Either file folders or code folders are configured.
    var hasAnyFolders: Bool { hasFolders || hasCode }

    /// True when the status line represents an error (rendered with an SF Symbol in views).
    var hasError: Bool {
        guard hasAnyFolders else { return false }
        if case .failed = status.activity { return true }
        if case .idle = status.activity, case .failed = download.phase { return true }
        return false
    }

    var isDownloading: Bool { download.isActive }

    var isIndexing: Bool {
        switch status.activity {
        case .indexing, .finishing: true
        case .idle: (status.code.indexing?.total ?? 0) > 0
        default: false
        }
    }

    /// One line for the menu and the windows: what the index is doing.
    var statusLine: String {
        let status = self.status
        guard hasAnyFolders else { return "No folders chosen yet" }
        if !hasFolders {
            switch status.activity {
            case .starting: return "Starting…"
            case .failed(let problem): return problem
            case .syncing: return "Checking folders…"
            default:
                if let line = downloadLine { return line }
                return codeStatusLine
            }
        }
        switch status.activity {
        case .starting: return "Starting…"
        case .failed(let problem): return problem
        case .syncing: return "Checking folders…"
        case .indexing(let done, let total):
            let percent = total > 0 ? Int((Double(done) / Double(total) * 100).rounded(.down)) : 0
            return "Indexing \(percent)% (\(done.formatted()) of \(total.formatted()))"
        case .finishing(let done, let total, let files):
            let percent = total > 0 ? Int((Double(done) / Double(total) * 100).rounded(.down)) : 0
            let which = files > 0 ? "\(files.formatted()) long \(files == 1 ? "file" : "files")" : "long files"
            return "Finishing \(which) (\(percent)%)"
        case .idle:
            if let line = downloadLine { return line }
            if let code = status.code.indexing, code.total > 0 {
                let percent = Int((Double(code.done) / Double(code.total) * 100).rounded(.down))
                return "Indexing code \(percent)% (\(code.done.formatted()) of \(code.total.formatted()))"
            }
            let waiting = "\(status.pending.formatted()) \(status.pending == 1 ? "file" : "files") waiting"
            if status.pending > 0, status.paused { return "Paused (\(waiting))" }
            if let until = status.heldUntil, !status.paused {
                // Outside the set hours: what's known to wait, and when indexing starts again.
                let when = "indexing from \(until.formatted(date: .omitted, time: .shortened))"
                if status.pending > 0 { return "\(waiting), \(when)" }
                return "\(status.searchable.formatted()) \(status.searchable == 1 ? "file" : "files") indexed, \(when)"
            }
            if status.pending > 0, let reason = status.waitingFor { return "\(waiting) (\(reason))" }
            if status.pending > 0 { return "\(waiting) to be indexed" }
            if status.unfinished > 0 {
                let rest = "\(status.unfinished.formatted()) long \(status.unfinished == 1 ? "file" : "files") to finish"
                if status.paused { return "Paused (\(rest))" }
                if let reason = status.waitingFor { return "\(rest) (\(reason))" }
            }
            return "\(status.searchable.formatted()) \(status.searchable == 1 ? "file" : "files") indexed"
                + (status.paused ? " (paused)" : "")
        }
    }

    /// While the model isn't there, how its download goes.
    private var downloadLine: String? {
        switch download.phase {
        case .ready: nil
        case .downloading: "Downloading model (\(Int(download.fraction * 100))%)"
        case .verifying: "Verifying model download…"
        case .retrying: "Model download waiting for network"
        case .failed: "Model download stopped"
        case .needed: (status.pending > 0 || status.code.pending > 0) ? "Model not downloaded" : nil
        }
    }

    /// 0…1 for the menubar ring and progress bars: the model download, then an indexing pass or the rest of long files.
    var progress: Double? {
        if download.isActive { return download.fraction }
        switch status.activity {
        case .indexing(let done, let total) where total > 0: return Double(done) / Double(total)
        case .finishing(let done, let total, _) where total > 0: return Double(done) / Double(total)
        case .idle:
            guard let code = status.code.indexing, code.total > 0 else { return nil }
            return Double(code.done) / Double(code.total)
        default: return nil
        }
    }

    /// One line about the code index, for Settings → Code: "812 code files indexed", "Indexing code 42% (10 of 24)".
    var codeStatusLine: String {
        let code = status.code
        guard hasCode else { return "Code search is off" }
        if !download.isReady { return "Code indexes once the model finishes downloading" }
        if let indexing = code.indexing, indexing.total > 0 {
            let percent = Int((Double(indexing.done) / Double(indexing.total) * 100).rounded(.down))
            return "Indexing code \(percent)% (\(indexing.done.formatted()) of \(indexing.total.formatted()))"
        }
        let waiting = code.pending > 0 ? ", \(code.pending.formatted()) waiting" : ""
        if code.pending > 0, status.paused { return "Paused (\(code.pending.formatted()) code files waiting)" }
        if code.pending > 0, let reason = status.waitingFor { return "\(code.pending.formatted()) code files waiting (\(reason))" }
        if code.pending > 0, let until = status.heldUntil {
            return "\(code.pending.formatted()) code files waiting, indexing from "
                + until.formatted(date: .omitted, time: .shortened)
        }
        // Code is read once the other folders have nothing waiting (the helper's order).
        if code.pending > 0, status.pending > 0 {
            let files = "\(code.pending.formatted()) code \(code.pending == 1 ? "file" : "files")"
            return files + " waiting (indexed after other files)"
        }
        return "\(code.searchable.formatted()) code \(code.searchable == 1 ? "file" : "files") indexed" + waiting
    }

    /// Exception badge for the search bar (paused while files wait); routine indexing appears in the footer.
    var activityBadge: String? {
        if status.paused, status.pending > 0 || status.code.pending > 0 { return "Indexing paused" }
        return nil
    }

    /// Why meaning search can't run yet (words still match), or nil.
    var meaningUnavailable: String? {
        guard !download.isReady else { return nil }
        if download.isActive {
            return "Matching words only until the model downloads (\(Int(download.fraction * 100))%)"
        }
        return "Matching words only: model not downloaded"
    }

    /// Why results may be incomplete right now, or nil.
    var resultsCaveat: String? {
        if let meaningUnavailable { return meaningUnavailable }
        if case .indexing(let done, let total) = status.activity, total > 0 {
            return "Still indexing (\(Int(Double(done) / Double(total) * 100))%): some files are not indexed yet"
        }
        if status.pending > 0 {
            return "\(status.pending.formatted()) \(status.pending == 1 ? "file is" : "files are") not indexed yet"
        }
        return nil
    }
}
