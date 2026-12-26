import Foundation

/// Timestamped lines in `<index folder>/app.log` and on stderr. This is how the app gets measured during
/// development (launch, sync, search and indexing timings), so lines say what happened and how long it took.
nonisolated final class AppLog: @unchecked Sendable {
    static let shared = AppLog()
    private let lock = NSLock()
    private var file: FileHandle?
    private var logURL: URL?
    private var writtenBytes: Int64 = 0
    static let maxLogBytes: Int64 = 5 * 1024 * 1024

    static func rotateIfNeeded(_ url: URL, maxBytes: Int64 = maxLogBytes) {
        let fm = FileManager.default
        guard let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value,
              size >= maxBytes else { return }
        let backup = URL(fileURLWithPath: url.path + ".old")
        try? fm.removeItem(at: backup)
        try? fm.moveItem(at: url, to: backup)
    }

    func open(in folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("app.log")
        Self.rotateIfNeeded(url)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        let end = (try? handle.seekToEnd()) ?? 0
        lock.withLock {
            try? file?.close()
            file = handle
            logURL = url
            writtenBytes = Int64(clamping: end)
        }
    }

    func write(_ message: String) {
        let data = Data("\(Self.timestamp()) \(message)\n".utf8)
        lock.withLock {
            if file != nil, writtenBytes + Int64(data.count) > Self.maxLogBytes, let url = logURL {
                try? file?.close()
                file = nil
                Self.rotateIfNeeded(url, maxBytes: max(0, Self.maxLogBytes - Int64(data.count)))
                if !FileManager.default.fileExists(atPath: url.path) {
                    FileManager.default.createFile(atPath: url.path, contents: nil)
                }
                if let handle = try? FileHandle(forWritingTo: url) {
                    let end = (try? handle.seekToEnd()) ?? 0
                    file = handle
                    writtenBytes = Int64(clamping: end)
                }
            }
            if let file, (try? file.write(contentsOf: data)) != nil {
                writtenBytes += Int64(data.count)
            }
            try? FileHandle.standardError.write(contentsOf: data)
        }
    }

    /// Local wall-clock time with milliseconds, e.g. "03:41:07.218".
    static func timestamp() -> String {
        var now = timeval()
        gettimeofday(&now, nil)
        var seconds = now.tv_sec
        var parts = tm()
        localtime_r(&seconds, &parts)
        return String(format: "%02d:%02d:%02d.%03d", parts.tm_hour, parts.tm_min, parts.tm_sec, now.tv_usec / 1000)
    }
}

nonisolated func log(_ message: String) {
    AppLog.shared.write(message)
}

/// Milliseconds from `start` to `end` (default: now), for log lines.
nonisolated func ms(since start: Date, until end: Date = Date()) -> String {
    String(format: "%.0f ms", end.timeIntervalSince(start) * 1000)
}
