import DigUpKit
import Foundation

/// How much there is to index in a folder and how long the first pass takes, from `digup estimate --json` (run as
/// the helper: it crawls, asks Spotlight, and opens PDF and media headers, none of which should weigh on the app).
nonisolated struct FolderEstimate: Identifiable, Sendable {
    let folder: String
    let seconds: Double
    let files: [FileKind: Int]
    let pdfPages: Int
    let audioSeconds: Double
    let videoSeconds: Double
    /// Long PDFs and documents get their first pages in the first pass (`seconds`), and the rest once everything else
    /// is in: this long.
    var laterSeconds = 0.0
    var longFiles = 0
    /// For code search: about how big its part of the code index gets on disk.
    var bytes = 0.0
    /// False when macOS doesn't let DigUp read the folder (it was denied in the privacy prompt).
    let readable: Bool
    /// The estimate never came (the helper stopped early).
    var failed = false
    /// One level down, the subfolders with something to index (their own seconds and files), biggest first.
    var subfolders: [FolderEstimate] = []
    var id: String { folder }
}

enum Estimates {
    /// The app's index folder: the helper estimates with what indexing has measured on this Mac (`MeasuredCosts`, kept
    /// there), and keeps its speed check there the first time.
    nonisolated(unsafe) static var indexDirectory: URL?

    /// Estimates each folder in turn, leaving out what's skipped, calling `update` (on the main actor) as each one
    /// arrives. `code`: what code search would read there (`digup estimate --code`). Returns the helper, for stopping it
    /// when nothing wants its answers any more (it ends by itself when the app does).
    /// Registry of active estimate coordinators so explicit cancellation is distinguished from unexpected signal crashes.
    private nonisolated static let registry = EstimateCoordinatorRegistry()

    /// Cancels an active estimate helper so remaining folders are not reported as crashed.
    nonisolated static func cancel(_ process: Process) {
        registry.take(for: process)?.markCancelled()
        if process.isRunning { process.terminate() }
    }

    @discardableResult
    static func run(_ folders: [URL], excluded: [URL] = [], types: [String] = [], code: Bool = false,
                    update: @escaping @MainActor @Sendable (FolderEstimate) -> Void) -> Process? {
        let process = Process()
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/digup")
        var arguments = ["estimate", "--json"]
        if let indexDirectory { arguments += ["--index", indexDirectory.path] }
        if code { arguments.append("--code") }
        for folder in excluded { arguments += ["--exclude", folder.path] }
        if !types.isEmpty { arguments += ["--exclude-ext", types.joined(separator: ",")] }
        process.arguments = arguments + folders.map(\.path)
        process.qualityOfService = .userInitiated
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let paths = folders.map(\.path)
        let coordinator = EstimateStreamCoordinator(paths: paths, process: process, update: update)
        registry.set(coordinator, for: process)
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                try? handle.close()
                coordinator.receiveEOF()
                return
            }
            coordinator.receive(data)
        }
        // If the helper stops early, finalize remaining folders once stdout EOF has drained.
        process.terminationHandler = { process in
            let status = process.terminationStatus
            let terminated = process.terminationReason == .uncaughtSignal
            coordinator.terminated(status: status, bySignal: terminated)
        }
        do {
            try process.run()
        } catch {
            registry.take(for: process)
            output.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            try? output.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            log("estimate: can't run the helper: \(error)")
            for folder in paths {
                update(FolderEstimate(folder: folder, seconds: 0, files: [:], pdfPages: 0, audioSeconds: 0,
                                      videoSeconds: 0, readable: true, failed: true))
            }
            return nil
        }
        return process
    }

    fileprivate nonisolated static func unregister(_ key: ObjectIdentifier) {
        registry.remove(key)
    }

    fileprivate nonisolated static func decode(_ line: Data) -> FolderEstimate? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        return decode(object)
    }

    private nonisolated static func decode(_ object: [String: Any]) -> FolderEstimate? {
        guard let folder = object["folder"] as? String else { return nil }
        var files: [FileKind: Int] = [:]
        for (key, value) in object["files"] as? [String: Int] ?? [:] {
            if let kind = FileKind(rawValue: key) { files[kind] = value }
        }
        return FolderEstimate(folder: folder, seconds: object["seconds"] as? Double ?? 0, files: files,
                              pdfPages: object["pdf_pages"] as? Int ?? 0,
                              audioSeconds: object["audio_seconds"] as? Double ?? 0,
                              videoSeconds: object["video_seconds"] as? Double ?? 0,
                              laterSeconds: object["later_seconds"] as? Double ?? 0,
                              longFiles: object["long_files"] as? Int ?? 0,
                              bytes: object["bytes"] as? Double ?? 0,
                              readable: object["readable"] as? Bool ?? true,
                              subfolders: (object["subfolders"] as? [[String: Any]] ?? []).compactMap(decode))
    }
}

private nonisolated final class EstimateCoordinatorRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [ObjectIdentifier: EstimateStreamCoordinator] = [:]

    func set(_ coordinator: EstimateStreamCoordinator, for process: Process) {
        lock.withLock { entries[ObjectIdentifier(process)] = coordinator }
    }

    @discardableResult
    func take(for process: Process) -> EstimateStreamCoordinator? {
        lock.withLock { entries.removeValue(forKey: ObjectIdentifier(process)) }
    }

    func remove(_ key: ObjectIdentifier) {
        lock.withLock { entries.removeValue(forKey: key) }
    }
}

/// Serializes stdout reads, EOF draining, and process termination so final JSON lines are never lost to a race.
private nonisolated final class EstimateStreamCoordinator: @unchecked Sendable {
    private let queue = DispatchQueue(label: "DigUp.estimate.stream", qos: .userInitiated)
    private let paths: [String]
    private let processKey: ObjectIdentifier
    private let update: @MainActor @Sendable (FolderEstimate) -> Void
    private let lines = LineBuffer()
    private let cancelLock = NSLock()
    private var cancelled = false
    private var reported = Set<String>()
    private var eofReached = false
    private var exitInfo: (status: Int32, bySignal: Bool)?
    private var finalized = false

    init(paths: [String], process: Process, update: @escaping @MainActor @Sendable (FolderEstimate) -> Void) {
        self.paths = paths
        self.processKey = ObjectIdentifier(process)
        self.update = update
    }

    func markCancelled() {
        cancelLock.withLock { cancelled = true }
    }

    private var isCancelled: Bool {
        cancelLock.withLock { cancelled }
    }

    func receive(_ data: Data) {
        queue.async { [self] in
            for line in lines.append(data) {
                emit(line)
            }
        }
    }

    func receiveEOF() {
        queue.async { [self] in
            if let trailing = lines.flush() {
                emit(trailing)
            }
            eofReached = true
            finalizeIfReady()
        }
    }

    func terminated(status: Int32, bySignal: Bool) {
        queue.async { [self] in
            exitInfo = (status, bySignal)
            if eofReached {
                finalizeIfReady()
            } else {
                // Safety fallback if a descriptor leaked and EOF never arrives.
                queue.asyncAfter(deadline: .now() + 2.0) { [self] in
                    eofReached = true
                    finalizeIfReady()
                }
            }
        }
    }

    private func emit(_ line: Data) {
        guard !isCancelled, let estimate = Estimates.decode(line) else { return }
        reported.insert(estimate.folder)
        let update = self.update
        DispatchQueue.main.async { MainActor.assumeIsolated { update(estimate) } }
    }

    private func finalizeIfReady() {
        guard !finalized, eofReached, let exitInfo else { return }
        finalized = true
        Estimates.unregister(processKey)
        let left = paths.filter { !reported.contains($0) }
        guard !left.isEmpty, !isCancelled else { return }
        let how = exitInfo.bySignal ? "signal \(exitInfo.status)" : "exit \(exitInfo.status)"
        log("estimate: the helper stopped (\(how)) before \(left.count) folders")
        let update = self.update
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                for folder in left {
                    update(FolderEstimate(folder: folder, seconds: 0, files: [:], pdfPages: 0, audioSeconds: 0,
                                          videoSeconds: 0, readable: true, failed: true))
                }
            }
        }
    }
}

/// Splits a byte stream into lines (a pipe delivers whatever is ready, not whole lines).
nonisolated final class LineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    func append(_ data: Data) -> [Data] {
        lock.withLock {
            buffer.append(data)
            var lines: [Data] = []
            while let newline = buffer.firstIndex(of: 0x0A) {
                lines.append(Data(buffer[buffer.startIndex..<newline]))
                buffer.removeSubrange(buffer.startIndex...newline)
            }
            return lines
        }
    }

    func flush() -> Data? {
        lock.withLock {
            guard !buffer.isEmpty else { return nil }
            let trailing = buffer
            buffer.removeAll(keepingCapacity: false)
            return trailing
        }
    }
}

/// "~8 s", "~2 min", or "< 1 s" for a few short files.
nonisolated func approximately(_ seconds: Double) -> String {
    seconds < 1 ? "< 1 s" : "~\(roughDuration(seconds))"
}

/// "< 1 s", "8 s", "2 min", "1.5 h": the precision an estimate deserves.
nonisolated func roughDuration(_ seconds: Double) -> String {
    guard seconds.isFinite else { return "< 1 s" }
    switch seconds {
    case ..<1: return "< 1 s"
    case ..<90: return "\(Int(seconds.rounded())) s"
    case ..<5400: return "\(Int((seconds / 60).rounded())) min"
    default: return String(format: "%.1f h", seconds / 3600)
    }
}

/// "40 MB", "1.2 GB": rounded to match `bytes(_:)` consistently.
nonisolated func roughBytes(_ count: Double) -> String {
    let clamped = max(0, count.isFinite ? count : 0)
    let rounded: Int64 = clamped < 10_000_000 ? Int64(clamped.rounded())
        : Int64((clamped / 1_000_000).rounded() * 1_000_000)
    return bytes(rounded)
}
