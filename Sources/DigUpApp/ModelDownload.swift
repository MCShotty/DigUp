import AppKit
import DigUpKit
import Foundation
import Observation

/// Gets the model onto this Mac: ggml-org's two Q8_0 files from Hugging Face (865 MB), the text part first.
///
/// - Resumable: a file downloads into `<name>.partial`, and an interrupted download carries on from where it stopped
///   (an HTTP range), after a relaunch too.
/// - Checked: a finished file must have the exact size and SHA-256 in `ModelFiles` before it gets its real name, so a
///   file under its real name is always whole.
/// - Network problems retry by themselves (2 s, 5 s, 15 s, then every 30 s). A full disk, or a file that fails its
///   check twice, waits for the user (`start()` again).
/// - The folder is excluded from Time Machine: the files can always be downloaded again.
///
/// This is the app's only network use. It starts when onboarding's Get Started is clicked, or at launch when a set-up
/// app finds its model missing (an update that brings a new model). A file that's already in the Hugging Face cache
/// (`hf download`, llama.cpp users) is copied from there instead (an APFS clone: no time, no space), and checked the same.
/// So are files chosen by hand (`use`), for networks that block Hugging Face.
@Observable
final class ModelDownload {
    enum Phase: Equatable {
        case needed            // files missing, waiting for the go-ahead
        case downloading
        case verifying
        case retrying(String)  // a network problem: tries again by itself
        case failed(String)    // needs the user
        case ready
    }

    private(set) var phase: Phase
    /// Bytes on disk over both files, what earlier runs left included.
    private(set) var received: Int64 = 0
    private(set) var bytesPerSecond: Double = 0
    let total = ModelFiles.totalBytes
    let folder: URL

    @ObservationIgnored var onReady: () -> Void = {}
    @ObservationIgnored private var fetcher: FileFetcher?
    @ObservationIgnored private var retryWork: DispatchWorkItem?
    @ObservationIgnored private var failuresInARow = 0
    @ObservationIgnored private var failedChecks = 0
    @ObservationIgnored private var samples: [(time: Date, bytes: Int64)] = []
    @ObservationIgnored private var fileStarted = Date()
    @ObservationIgnored private var lastLogged = Date.distantPast
    @ObservationIgnored private let attempts = AttemptCounter()
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "DigUp.modelDownload", qos: .utility)
    /// Files whose `.partial` was chosen by hand (`use`): one that fails its check says so rather than downloading.
    @ObservationIgnored private var chosen = Set<String>()
    /// Files whose Hugging Face cache copy failed to copy or failed verification: bypassed in favor of HTTP download.
    @ObservationIgnored private var failedCacheCopies = Set<String>()
    /// The file currently being verified from the Hugging Face cache (so a bad copy doesn't burn HTTP retry attempts).
    @ObservationIgnored private var activeCacheCopy: String?

    init(folder: URL) {
        self.folder = folder
        phase = ModelFiles.missing(in: folder).isEmpty ? .ready : .needed
        received = bytesOnDisk()
    }

    var isReady: Bool { phase == .ready }
    var isActive: Bool {
        switch phase {
        case .downloading, .verifying, .retrying: true
        default: false
        }
    }
    var fraction: Double { min(1, Double(received) / Double(total)) }
    var secondsLeft: Double? {
        guard phase == .downloading, bytesPerSecond > 0 else { return nil }
        return Double(total - received) / bytesPerSecond
    }

    /// "42%, about 1 min left", "Checking the download…", "Waiting for the network…"
    var progressText: String {
        switch phase {
        case .needed: return "Not downloaded yet"
        case .downloading:
            let percent = percentText(fraction)
            guard let left = secondsLeft else { return percent }
            return percent + ", " + (left < 60 ? "< 1 min left" : "about \(roughDuration(left)) left")
        case .verifying: return "Checking the download…"
        case .retrying: return "Waiting for the network…"
        case .failed(let message): return message
        case .ready: return "Ready"
        }
    }

    /// Starts, resumes or retries; does nothing while it runs (waiting for the network included) or once it's done.
    func start() {
        switch phase {
        case .ready, .downloading, .verifying: return
        default: break
        }
        guard fetcher == nil else { return }   // one download at a time: two would write the same .partial
        retryWork?.cancel()
        failedChecks = 0
        next()
    }

    private func next() {
        let missing = ModelFiles.missing(in: folder)
        guard let file = missing.first else {
            phase = .ready
            received = total
            activeCacheCopy = nil
            log("model: ready in \(tildePath(folder.path))")
            onReady()
            return
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var folder = self.folder
            try folder.setResourceValues(values)
        } catch {
            phase = .failed("Can't create \(tildePath(folder.path)). Check disk permissions or free space.")
            log("model: can't create \(folder.path): \(error)")
            return
        }
        let needed = missing.reduce(Int64(0)) { sum, item in
            sum + max(0, item.bytes - min(partialBytes(of: item), item.bytes))
        } + 200_000_000
        if let free = freeSpace(), free < needed {
            phase = .failed("Needs \(bytes(needed)) free on this disk. Free up space and retry.")
            log("model: needs \(bytes(needed)) free, \(bytes(free)) is free")
            return
        }
        if !chosen.contains(file.name), !failedCacheCopies.contains(file.name),
           let cached = ModelFiles.cachedCopy(of: file) {
            phase = .verifying
            activeCacheCopy = file.name
            let current = attempts.next()
            let partial = folder.appendingPathComponent(file.name + ".partial")
            ioQueue.async { [weak self, attempts] in
                guard attempts.isCurrent(current) else { return }
                try? FileManager.default.removeItem(at: partial)
                let resolved = cached.resolvingSymlinksInPath()
                let copied = (try? FileManager.default.copyItem(at: resolved, to: partial)) != nil
                DispatchQueue.main.async { [weak self] in
                    guard let self, attempts.isCurrent(current) else { return }
                    log("model: \(file.name) " + (copied ? "copied from the Hugging Face cache"
                                                          : "is in the Hugging Face cache but couldn't be copied"))
                    if copied {
                        fileStarted = Date()
                        finished(file, .downloaded(partial))
                    } else {
                        activeCacheCopy = nil
                        failedCacheCopies.insert(file.name)
                        download(file)
                    }
                }
            }
            return
        }
        download(file)
    }

    private func download(_ file: ModelFiles.File) {
        activeCacheCopy = nil
        let done = completedBytes()
        let resumeAt = partialBytes(of: file)
        log("model: downloading \(file.name)" + (resumeAt > 0 ? " from \(bytes(resumeAt)) (resumed)" : ""))
        phase = .downloading
        fileStarted = Date()
        bytesPerSecond = 0
        samples = []
        let current = attempts.next()   // callbacks from an earlier attempt are ignored
        let fetcher = FileFetcher(file: file, folder: folder, progress: { [weak self, attempts] written in
            DispatchQueue.main.async { [weak self] in
                guard let self, attempts.isCurrent(current) else { return }
                progress(done + written)
            }
        }, waiting: { [weak self, attempts] in
            DispatchQueue.main.async { [weak self] in
                guard let self, attempts.isCurrent(current) else { return }
                phase = .retrying("Waiting for a network connection")
                log("model: waiting for a network connection")
            }
        }, done: { [weak self, attempts] outcome in
            DispatchQueue.main.async { [weak self] in
                guard let self, attempts.isCurrent(current) else { return }
                finished(file, outcome)
            }
        })
        self.fetcher = fetcher
        fetcher.start()
    }

    private func progress(_ onDisk: Int64) {
        if phase != .downloading { phase = .downloading }
        if onDisk > received { failuresInARow = 0 }   // bytes came: the link works again (a failure reports too)
        received = onDisk
        let now = Date()
        samples.append((now, onDisk))
        samples.removeAll { now.timeIntervalSince($0.time) > 6 }
        if let first = samples.first, now.timeIntervalSince(first.time) >= 1 {
            bytesPerSecond = Double(onDisk - first.bytes) / now.timeIntervalSince(first.time)
        }
        if now.timeIntervalSince(lastLogged) >= 10 {
            lastLogged = now
            log("model: \(progressText) (\(bytes(onDisk)) of \(bytes(total)), \(bytes(Int64(bytesPerSecond)))/s)")
        }
    }

    private func finished(_ file: ModelFiles.File, _ outcome: FileFetcher.Outcome) {
        fetcher = nil
        switch outcome {
        case .downloaded(let partial):
            let seconds = Date().timeIntervalSince(fileStarted)
            phase = .verifying
            let started = Date()
            let current = attempts.next()
            let fromCache = activeCacheCopy == file.name
            ioQueue.async { [weak self, folder, attempts] in
                guard attempts.isCurrent(current) else { return }
                let size = FileFetcher.size(of: partial)
                let hash = size == file.bytes ? try? ModelFiles.sha256(of: partial) : nil
                guard attempts.isCurrent(current) else { return }
                let good = hash == file.sha256
                var moveError: String?
                if good {
                    let destination = folder.appendingPathComponent(file.name)
                    do {
                        if FileManager.default.fileExists(atPath: destination.path) {
                            try FileManager.default.removeItem(at: destination)
                        }
                        try FileManager.default.moveItem(at: partial, to: destination)
                    } catch {
                        moveError = error.localizedDescription
                    }
                } else {
                    try? FileManager.default.removeItem(at: partial)
                }
                let moveFailure = moveError
                DispatchQueue.main.async { [weak self] in
                    guard let self, attempts.isCurrent(current) else { return }
                    if let moveFailure {
                        log("model: couldn't install \(file.name): \(moveFailure)")
                        chosen.remove(file.name)
                        activeCacheCopy = nil
                        received = bytesOnDisk()
                        phase = .failed("Couldn't save \(file.name): \(moveFailure). Check free space and permissions.")
                        return
                    }
                    log("model: \(file.name) \(good ? "checked" : "FAILED its check (\(size) of \(file.bytes) bytes)") in "
                        + "\(ms(since: started)), downloaded in \(String(format: "%.1f s", seconds))")
                    if good {
                        chosen.remove(file.name)
                        failedCacheCopies.remove(file.name)
                        activeCacheCopy = nil
                        failedChecks = 0
                        next()
                    } else if chosen.remove(file.name) != nil {
                        activeCacheCopy = nil
                        // Chosen by hand: say so, rather than download what the network may block.
                        phase = .failed("The selected \(file.name) didn't match the expected checksum. Download or select the original file.")
                    } else if fromCache {
                        activeCacheCopy = nil
                        failedCacheCopies.insert(file.name)
                        received = bytesOnDisk()
                        log("model: cached copy of \(file.name) failed verification; downloading instead")
                        next()
                    } else {
                        failedChecks += 1
                        received = bytesOnDisk()
                        if failedChecks >= 2 {
                            phase = .failed("The downloaded file failed verification twice. Retry download or select the model files manually.")
                        } else {
                            next()
                        }
                    }
                }
            }
        case .failed(let message, let retry):
            received = bytesOnDisk()
            bytesPerSecond = 0
            activeCacheCopy = nil
            guard retry else {
                phase = .failed(message)
                log("model: stopped: \(message)")
                return
            }
            let delays: [Double] = [2, 5, 15, 30]
            let delay = delays[min(failuresInARow, delays.count - 1)]
            failuresInARow += 1
            phase = .retrying(message)
            log("model: \(message.trimmingCharacters(in: CharacterSet(charactersIn: "."))); trying again in \(Int(delay)) s")
            let work = DispatchWorkItem { [weak self] in
                guard let self, case .retrying = phase else { return }
                next()
            }
            retryWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    // MARK: Files chosen by hand

    /// The model's two files, got some other way (on another network, from a mirror, a colleague's copy) where
    /// Hugging Face is blocked. Each goes where a download would put it (`<name>.partial`; an APFS clone when it can
    /// be) and is checked the same way, size and SHA-256, before it's used. A file counts by its size, and so by its
    /// name only at the right size (a smaller one would be taken for a download to resume). What's still missing
    /// afterwards downloads as usual.
    func use(_ urls: [URL]) {
        let missing = ModelFiles.missing(in: folder)
        var picked: [(file: ModelFiles.File, url: URL)] = []
        var alreadyPresent = false
        let expected = ModelFiles.all.map { "\($0.name) (\(bytes($0.bytes)))" }.joined(separator: " and ")
        var problem = "Those aren't the expected model files: \(expected)."
        for url in urls {
            let size = FileFetcher.size(of: url)
            guard let file = ModelFiles.all.first(where: { $0.bytes == size }) else {
                if let named = ModelFiles.all.first(where: { $0.name == url.lastPathComponent }) {
                    problem = "The selected \(named.name) is \(bytes(size)), expected \(bytes(named.bytes))."
                }
                continue
            }
            if !missing.contains(file) {
                alreadyPresent = true
                continue
            }
            if !picked.contains(where: { $0.file == file }) {
                picked.append((file, url))
            }
        }
        guard !picked.isEmpty else {
            if alreadyPresent {
                if missing.isEmpty {
                    phase = .ready
                    received = total
                    onReady()
                    return
                }
                problem = "That file is already installed; select \(missing.map(\.name).joined(separator: " and "))."
            }
            log("model: none of the chosen files is a model file (\(urls.map(\.lastPathComponent))): \(problem)")
            if case .retrying = phase {
                retryWork?.cancel()
                retryWork = nil
                fetcher?.cancel()
                fetcher = nil
                phase = .failed(problem)
            } else if phase != .ready, !isActive {
                phase = .failed(problem)
            }
            return
        }
        let copyNeeded = picked.reduce(Int64(0)) { sum, item in
            sum + max(0, item.file.bytes - min(partialBytes(of: item.file), item.file.bytes))
        } + 200_000_000
        if let free = freeSpace(), free < copyNeeded {
            phase = .failed("Needs \(bytes(copyNeeded)) free on this disk. Free up space and retry.")
            log("model: chosen files need \(bytes(copyNeeded)) free, \(bytes(free)) is free")
            return
        }
        // What was downloading stops: these take its place (a stopped fetcher's callbacks are ignored).
        fetcher?.cancel()
        fetcher = nil
        activeCacheCopy = nil
        let current = attempts.next()
        retryWork?.cancel()
        phase = .verifying
        let filesToCopy = picked
        ioQueue.async { [weak self, folder, attempts] in
            guard attempts.isCurrent(current) else { return }
            var copied: [String] = []
            var failedNames: [String] = []
            var copyError: String?
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                copyError = error.localizedDescription
            }
            if copyError == nil {
                for (file, url) in filesToCopy {
                    guard attempts.isCurrent(current) else { return }
                    let partial = folder.appendingPathComponent(file.name + ".partial")
                    do {
                        if FileManager.default.fileExists(atPath: partial.path) {
                            try FileManager.default.removeItem(at: partial)
                        }
                        try FileManager.default.copyItem(at: url, to: partial)
                        copied.append(file.name)
                    } catch {
                        failedNames.append(file.name)
                        if copyError == nil { copyError = error.localizedDescription }
                    }
                }
            }
            let copiedFiles = copied
            let failedFiles = failedNames
            let copyFailure = copyError
            DispatchQueue.main.async { [weak self] in
                guard let self, attempts.isCurrent(current) else { return }
                if copiedFiles.isEmpty {
                    let detail = copyFailure ?? "permission denied or unreadable file"
                    log("model: couldn't copy chosen files: \(detail)")
                    phase = .failed("Couldn't copy the selected files (\(detail)). Check free space and permissions.")
                    return
                }
                chosen.formUnion(copiedFiles)
                received = bytesOnDisk()
                if !failedFiles.isEmpty {
                    let detail = copyFailure ?? "copy failed"
                    log("model: copied \(copiedFiles.joined(separator: ", ")), failed \(failedFiles.joined(separator: ", ")): \(detail)")
                    phase = .failed("Couldn't copy \(failedFiles.joined(separator: ", ")) (\(detail)). Check free space and permissions.")
                    return
                }
                log("model: chosen by hand: \(copiedFiles.joined(separator: ", "))")
                phase = .needed
                start()   // checks them, and downloads what's still missing
            }
        }
    }

    /// An open panel for `use`, as a sheet on `window` when there is one.
    func chooseFiles(for window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Use Model Files"
        panel.message = "Choose the model files you downloaded: "
            + ModelFiles.all.map(\.name).joined(separator: " and ") + "."
        let finish = { [weak self] (response: NSApplication.ModalResponse) in
            guard response == .OK else { return }
            self?.use(panel.urls)
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    /// Where the two files download from (the pinned revision), one a line: to fetch them on another network.
    static var links: String {
        ModelFiles.all.map(\.url.absoluteString).joined(separator: "\n")
    }

    // MARK: Disk

    private func partialBytes(of file: ModelFiles.File) -> Int64 {
        size(of: folder.appendingPathComponent(file.name + ".partial"))
    }

    private func completedBytes() -> Int64 {
        ModelFiles.all.filter { !ModelFiles.missing(in: folder).contains($0) }.reduce(0) { $0 + $1.bytes }
    }

    private func bytesOnDisk() -> Int64 {
        completedBytes() + ModelFiles.missing(in: folder).reduce(0) { $0 + min(partialBytes(of: $1), $1.bytes) }
    }

    private func size(of url: URL) -> Int64 {
        FileFetcher.size(of: url)
    }

    private func freeSpace() -> Int64? {
        var url = folder
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
        }
        return try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }
}

/// "865 MB", "1.2 GB".
nonisolated func bytes(_ count: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
}

/// Thread-safe generation counter so superseded background copies/verifications never touch files or mutate state.
private nonisolated final class AttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }

    func isCurrent(_ attempt: Int) -> Bool {
        lock.withLock { value == attempt }
    }
}

