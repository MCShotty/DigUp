import AVFoundation
import AVKit
import AppKit
import DigUpKit
import Observation
import PDFKit
import Quartz
import SwiftUI

// The page or moment that matched, wherever a result is looked at: Quick Look (Space) opens there, the default app
// opens there when it can be told to, and the preview pane plays a recording from there.

extension ResultRow {
    /// The PDF page that matched (1-based).
    var page: Int? {
        guard kind == .pdf, segment == .page || segment == .pageImage, let loc, loc.isFinite else { return nil }
        return Int(loc)
    }

    /// Seconds into a recording where the match starts.
    var moment: Double? {
        guard kind == .video || kind == .audio, segment == .frame || segment == .audio, let loc, loc.isFinite else {
            return nil
        }
        return loc
    }

    /// Where opening or Quick Look should go when it isn't the start: a page after the first, or a moment ("p. 3",
    /// "0:06").
    var jump: String? {
        if let page, page > 1 { return place }
        if let moment, moment >= 1 { return place }
        return nil
    }

    /// Quick Look's display state for the page or moment: what its own previews report as you page through a PDF or
    /// play a movie (`QLPreviewPanel.displayState`, "the currently displayed page … or the position in a movie").
    var quickLookState: [String: Any]? {
        if let page, page > 1 { return ["CurrentPage": page - 1] }
        if let moment, moment >= 1 { return ["CurrentTime": moment] }
        return nil
    }

    /// "Open at 0:06" when the recording's app can be told the moment (QuickTime Player, IINA), "Open p. N" for PDF
    /// pages after the first, else "Open file". Code opens in the editor chosen for it: "Open in Zed".
    var openTitle: String {
        if kind == .code, !CodeEditor.current.id.isEmpty { return "Open in \(CodeEditor.current.name)" }
        if let page, page > 1 { return "Open p. \(page)" }
        if let moment, moment >= 1, Opener.jumpsToMoments(url) { return "Open at \(Self.clock(moment))" }
        return "Open file"
    }

    /// The line a code result opens at: where the name is defined or the query's words are, else where its stretch
    /// starts (a notebook's at its top: editors can't be told a cell).
    var codeLine: Int {
        guard segment == .lines, let line = focus ?? loc, line.isFinite else { return 1 }
        return max(1, Int(line))
    }
}

/// Quick Look (Space) at the page or moment. Quick Look's panel takes a display state only once its preview is up:
/// set within ~0.1 s it's ignored (and a movie plays from the start); from ~0.6 s it holds, checked on screen
/// 2026-10-08. What it reads back is just the last value set, so it can't confirm the jump: it's set at 0.6 s and once
/// more at 1.2 s for a file that loads slowly (the time is absolute, so a second set that isn't needed changes nothing).
enum QuickLookMoment {
    private static var generation = 0

    static func show(_ row: ResultRow?, in panel: QLPreviewPanel) {
        generation += 1
        let current = generation
        guard let row, let state = row.quickLookState else { return }
        for delay in [0.6, 1.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard current == generation, panel.isVisible,
                      (panel.currentPreviewItem?.previewItemURL)?.path == row.url.path else { return }
                panel.displayState = state
                if delay == 0.6 { log("quick look: \(row.name) at \(row.place ?? "?")") }
            }
        }
    }
}

extension Engine {
    /// Opens `row` in its app: a PDF with words from its page to search for, a recording at its moment when the app
    /// can be told it (see `Opener`).
    func open(_ row: ResultRow) {
        if !Opener.dryRun { recordOpen(path: row.url.path) }
        if row.kind == .code { return CodeEditor.current.open(row.url, line: row.codeLine) }
        guard let page = row.page else { return Opener.open(row, searching: nil) }
        let (url, words) = (row.url, row.foundWords + row.terms)
        Task {
            let found = await Task.detached(priority: .userInitiated) { () -> String? in
                // The PDF's own text, as Preview will search it (not the index's, which may come from OCR).
                guard let document = PDFDocument(url: url), document.pageCount >= page else { return nil }
                let texts = (0..<page).map { document.page(at: $0)?.string ?? "" }
                return Landmark.find(page: page, texts: texts, words: words)
            }.value
            Opener.open(row, searching: found)
        }
    }

    /// Opens a folded near-duplicate sibling file and records it for local click-through ranking boosts.
    func open(path: String, isCode: Bool = false) {
        let url = URL(fileURLWithPath: path)
        if !Opener.dryRun { recordOpen(path: path) }
        if Opener.dryRun {
            log("open (dry run): \(url.lastPathComponent)")
            return
        }
        if isCode {
            CodeEditor.current.open(url, line: 1)
        } else {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Opens a result in its app:
/// - a PDF page: with words from that page to search for, as Spotlight opens documents (Preview fills its search with
///   them and lists the matches by page; it doesn't go to the first one by itself, checked 2026-10-08)
/// - a moment in QuickTime Player: it's asked to go there (macOS asks once whether DigUp may control it; without
///   that, the recording opens at the start)
/// - a moment in IINA: its URL scheme takes a start time
enum Opener {
    static let quickTime = "com.apple.QuickTimePlayerX"
    static let iina = "com.colliderli.iina"
    /// Debug runs (`-debugOpen dry`): say how it would open, and don't.
    static var dryRun = false

    /// The file's app can be told where in a recording to start.
    static func jumpsToMoments(_ url: URL) -> Bool {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return false }
        return [quickTime, iina].contains(Bundle(url: app)?.bundleIdentifier)
    }

    /// `words`: what to search for in a PDF (`Landmark.find`).
    static func open(_ row: ResultRow, searching words: String?) {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: row.url) else {
            if !dryRun { NSWorkspace.shared.open(row.url) }
            return
        }
        let appID = Bundle(url: app)?.bundleIdentifier
        let appName = app.deletingPathExtension().lastPathComponent
        let moment = row.moment.flatMap { $0 >= 1 ? $0 : nil }
        if dryRun {
            let how = if let words { "searching “\(words)”" }
                else if let moment, appID == iina || appID == quickTime { "at \(ResultRow.clock(moment))" }
                else { "at the start" }
            log("open (dry run): \(row.name) in \(appName) \(how)")
            return
        }
        if let words {
            log("open: \(row.name) in \(appName), searching “\(words)”")
            // The event alone, as the app's first event: given the file as well, NSWorkspace sends its own event,
            // without the search.
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.appleEvent = openEvent(row.url, searching: words)
            NSWorkspace.shared.openApplication(at: app, configuration: configuration)
        } else if let moment, appID == iina, let link = iinaLink(row.url, at: moment) {
            log("open: \(row.name) at \(ResultRow.clock(moment)) in IINA")
            NSWorkspace.shared.open(link)
        } else if let moment, appID == quickTime {
            log("open: \(row.name) at \(ResultRow.clock(moment)) in QuickTime Player")
            openInQuickTime(row.url, at: moment)
        } else {
            log("open: \(row.name)")
            NSWorkspace.shared.open(row.url)
        }
    }

    /// The Open Documents event, with the text to search for in them (keyAESearchText).
    static func openEvent(_ url: URL, searching text: String) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
                                           eventID: AEEventID(kAEOpenDocuments), targetDescriptor: nil,
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        let files = NSAppleEventDescriptor.list()
        files.insert(NSAppleEventDescriptor(fileURL: url), at: 0)
        event.setParam(files, forKeyword: keyDirectObject)
        event.setParam(NSAppleEventDescriptor(string: text), forKeyword: AEKeyword(keyAESearchText))
        return event
    }

    static func iinaLink(_ url: URL, at seconds: Double) -> URL? {
        var components = URLComponents(string: "iina://open")
        components?.queryItems = [URLQueryItem(name: "url", value: url.absoluteString),
                                  URLQueryItem(name: "mpv_start", value: String(format: "%.1f", seconds))]
        return components?.url
    }

    /// osascript rather than NSAppleScript: macOS's "control QuickTime Player?" question would otherwise block the
    /// main thread until it's answered. The time goes over as whole milliseconds (a decimal point depends on locale).
    private static func openInQuickTime(_ url: URL, at seconds: Double) {
        let script = """
            on run argv
                set theFile to POSIX file (item 1 of argv)
                set theTime to (item 2 of argv as integer) / 1000
                tell application "QuickTime Player"
                    activate
                    set theDocument to open theFile
                    set current time of theDocument to theTime
                    try
                        set miniaturized of (first window whose document is theDocument) to false
                    end try
                    play theDocument
                    return current time of theDocument
                end tell
            end run
            """
        let millis = seconds.isFinite && seconds > 0 ? Int(min(seconds, 360_000_000) * 1000) : 0
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, url.path, String(millis)]
        let errors = Pipe(), output = Pipe()
        process.standardError = errors
        process.standardOutput = output
        let outData = LockedData()
        let errData = LockedData()
        let exitStatus = LockedStatus()
        let group = DispatchGroup()
        let outHandle = LockedHandle(output.fileHandleForReading)
        let errHandle = LockedHandle(errors.fileHandleForReading)
        group.enter()
        process.terminationHandler = { finished in
            exitStatus.set(finished.terminationStatus)
            group.leave()
        }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            group.leave()
            try? outHandle.handle.close()
            try? errHandle.handle.close()
            NSWorkspace.shared.open(url)
            return
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outData.set(outHandle.handle.readDataToEndOfFile())
            try? outHandle.handle.close()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errData.set(errHandle.handle.readDataToEndOfFile())
            try? errHandle.handle.close()
            group.leave()
        }
        group.notify(queue: .main) {
            MainActor.assumeIsolated {
                if exitStatus.value() == 0 {
                    let at = String(data: outData.value(), encoding: .utf8) ?? ""
                    log("open: QuickTime Player is at \(at.trimmingCharacters(in: .whitespacesAndNewlines)) s")
                } else {
                    let message = String(data: errData.value(), encoding: .utf8) ?? ""
                    log("open: QuickTime Player didn't go to the moment (\(message.trimmingCharacters(in: .whitespacesAndNewlines)))")
                    // Not allowed to control it (-1743), no answer to macOS's question (-1712), or any other failure: open
                    // it the plain way (a recording that did open just comes forward).
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }
}

private nonisolated final class LockedHandle: @unchecked Sendable {
    let handle: FileHandle

    init(_ handle: FileHandle) {
        self.handle = handle
    }
}

private nonisolated final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func set(_ data: Data) { lock.withLock { storage = data } }
    func value() -> Data { lock.withLock { storage } }
}

private nonisolated final class LockedStatus: @unchecked Sendable {
    private let lock = NSLock()
    private var status: Int32 = -1

    func set(_ value: Int32) { lock.withLock { status = value } }
    func value() -> Int32 { lock.withLock { status } }
}

/// Plays the selected recording in the preview pane, from the moment that matched. One at a time; it stops when the
/// selection moves, or the panel or window closes.
@Observable
final class PreviewPlayback {
    static let shared = PreviewPlayback()

    private(set) var playingKey: String?
    private(set) var isPlaying = false
    /// Seconds into the recording, while it plays.
    private(set) var time: Double = 0
    /// Plain error message when playback fails for the current item.
    private(set) var error: String?
    @ObservationIgnored private(set) var player: AVPlayer?
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var itemStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var ended = false
    @ObservationIgnored private var generation = 0
    /// Debug runs keep quiet.
    @ObservationIgnored var muted = false

    func isCurrent(_ row: ResultRow) -> Bool { playingKey == row.previewKey }

    /// Play/pause for this row; a different row (or one that reached the end or failed) starts from its moment.
    func toggle(_ row: ResultRow) {
        if isCurrent(row), let player, error == nil {
            if isPlaying {
                player.pause()
                isPlaying = false
            } else if ended {
                play(row)
            } else {
                player.play()
                isPlaying = true
            }
            return
        }
        play(row)
    }

    func play(_ row: ResultRow) {
        stop()
        generation += 1
        let current = generation
        let item = AVPlayerItem(url: row.url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = muted
        let moment = (row.moment.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }) ?? 0
        let start = CMTime(seconds: moment, preferredTimescale: 600)
        ended = false
        error = nil
        seeking = true
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == current else { return }
                self.isPlaying = false
                self.ended = true
            }
        }
        itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            let failed = observed.status == .failed
            let reason = observed.error?.localizedDescription
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == current, failed else { return }
                    let message = reason.flatMap { $0.isEmpty ? nil : $0 } ?? "Unable to play this file."
                    log("preview: playback failed (\(message))")
                    self.player?.pause()
                    self.seeking = false
                    self.isPlaying = false
                    self.error = message
                }
            }
        }
        statusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, change in
            let controlStatus = change.newValue
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == current, !self.seeking, self.error == nil else { return }
                    let playing = controlStatus == .playing || controlStatus == .waitingToPlayAtSpecifiedRate
                    if self.isPlaying != playing { self.isPlaying = playing }
                    if playing { self.ended = false }
                }
            }
        }
        player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == current else { return }
                    self.seeking = false
                    guard finished, self.error == nil else {
                        self.isPlaying = false
                        return
                    }
                    if self.isPlaying { self.player?.play() }
                }
            }
        }
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
                                                  queue: .main) { [weak self] time in
            let seconds = time.seconds
            guard seconds.isFinite, seconds >= 0 else { return }
            MainActor.assumeIsolated { self?.time = seconds }
        }
        self.player = player
        playingKey = row.previewKey
        time = moment
        isPlaying = true
        log("preview: playing \(row.name) from \(ResultRow.clock(moment))")
    }

    func stop(for key: String? = nil) {
        if let key, playingKey != key { return }
        generation += 1
        seeking = false
        statusObservation?.invalidate()
        statusObservation = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        ended = false
        error = nil
        guard let player else { return }
        player.pause()
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
        self.player = nil
        playingKey = nil
        isPlaying = false
    }
}

/// AVKit's player view, for a video playing in the preview pane.
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = false
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}
