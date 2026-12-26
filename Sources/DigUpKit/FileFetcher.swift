#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Foundation

/// Downloads one model file into `<folder>/<name>.partial`, resuming from what's there (an HTTP range, kept across
/// Hugging Face's redirect to its CDN), writing as it comes (memory stays small), and saying how far it got. The app's
/// `ModelDownload` and the helper's `download-model` both use it; checking the file (size, SHA-256) is theirs. It reports
/// the bytes on disk at most 5 times a second, then how it went, on its own queue.
public final class FileFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    public enum Outcome: Sendable {
        case downloaded(URL)
        case failed(String, retry: Bool)
    }

    enum ResponseDecision: Equatable {
        case accept(offset: Int64)
        case reject(message: String, retry: Bool, deletePartial: Bool)
    }

    private let file: ModelFiles.File
    private let partial: URL
    private let progress: @Sendable (Int64) -> Void
    private let waiting: @Sendable () -> Void
    private let done: @Sendable (Outcome) -> Void
    private let stateLock = NSLock()
    private var cancelled = false
    private var finished = false
    private var task: URLSessionDataTask?
    private var finalDigest: String?
    // The session's delegate queue only (after `start`), except `session` read under `stateLock` on Darwin.
    private var session: URLSession?
    private var handle: FileHandle?
    private var written: Int64 = 0
    private var responseStatus: Int = 0
    private var responseStartOffset: Int64 = 0
    private var responseExpectedLength: Int64 = -1
    private var hasher: SHA256?
    private var problem: (message: String, retry: Bool)?
    private var reportedUptime: TimeInterval = -Double.infinity

    /// Lowercase hex SHA-256 computed incrementally during a fresh (`offset == 0`) download, when available.
    public var computedSHA256: String? {
        stateLock.withLock { finalDigest }
    }

    public init(file: ModelFiles.File, folder: URL, progress: @escaping @Sendable (Int64) -> Void,
         waiting: @escaping @Sendable () -> Void, done: @escaping @Sendable (Outcome) -> Void) {
        self.file = file
        partial = folder.appendingPathComponent(file.name + ".partial")
        self.progress = progress
        self.waiting = waiting
        self.done = done
    }

    /// The file's size now. (Not through URL resource values: a URL keeps the first size it read, so asking the same
    /// URL again after the download said the resumed file was still as small as when it resumed.)
    public static func size(of url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Parses an RFC 9110 `Content-Range: bytes <start>-<end>/<total>` header case-insensitively.
    static func parseContentRange(_ header: String?) -> (start: Int64, end: Int64, total: Int64)? {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let parts = raw.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard parts.count == 2, parts[0].lowercased() == "bytes" else { return nil }
        let spec = parts[1].trimmingCharacters(in: .whitespaces)
        let slashParts = spec.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard slashParts.count == 2 else { return nil }
        let dashParts = slashParts[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard dashParts.count == 2,
              let start = Int64(dashParts[0]),
              let end = Int64(dashParts[1]),
              let total = Int64(slashParts[1]),
              start >= 0, end >= start, total > 0, end < total else {
            return nil
        }
        return (start, end, total)
    }

    private static func isHTMLContentType(_ contentType: String?) -> Bool {
        guard let raw = contentType else { return false }
        let mediaType = raw.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return mediaType == "text/html" || mediaType == "application/xhtml+xml"
    }

    /// Formats a `URLSession` / `URLError` with its underlying libcurl/OS/TLS diagnostic when present.
    static func describeError(_ error: Error) -> String {
        let nsError = error as NSError
        var parts = [nsError.localizedDescription]
        if let reason = nsError.userInfo[NSLocalizedFailureReasonErrorKey] as? String,
           !reason.isEmpty, !parts[0].contains(reason) {
            parts.append(reason)
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            let detail = "\(underlying.domain) \(underlying.code): \(underlying.localizedDescription)"
            if !parts[0].contains(underlying.localizedDescription) {
                parts.append(detail)
            } else {
                parts.append("\(underlying.domain) \(underlying.code)")
            }
        } else if nsError.domain == NSURLErrorDomain {
            parts.append("\(nsError.domain) \(nsError.code)")
        }
        return parts.joined(separator: " — ")
    }

    /// Pure HTTP response validation used by `didReceive response` (and unit-tested directly).
    static func validateResponse(status: Int, expectedContentLength: Int64, contentRange: String?,
                                 written: Int64, fileBytes: Int64, host: String,
                                 contentType: String? = nil) -> ResponseDecision {
        if (status == 200 || status == 206), isHTMLContentType(contentType) {
            return .reject(
                message: "Unexpected HTML page from \(host) (captive portal or proxy error)",
                retry: true,
                deletePartial: false
            )
        }
        switch status {
        case 206:
            guard let parsed = parseContentRange(contentRange),
                  parsed.start == written,
                  parsed.total == fileBytes,
                  parsed.end >= parsed.start,
                  parsed.end < fileBytes else {
                // Not where we asked: start the file over next time.
                return .reject(message: "The download couldn't resume", retry: true, deletePartial: true)
            }
            let chunkBytes = parsed.end - parsed.start + 1
            let validLength = expectedContentLength < 0 || expectedContentLength == chunkBytes
            guard validLength else {
                return .reject(message: "The download couldn't resume", retry: true, deletePartial: true)
            }
            return .accept(offset: written)
        case 200:
            // Reject captive-portal / proxy error pages returning 200 OK with wrong size BEFORE truncating `.partial`.
            if expectedContentLength >= 0 && expectedContentLength != fileBytes {
                return .reject(
                    message: "Unexpected download size from \(host) (\(expectedContentLength) bytes, expected \(fileBytes))",
                    retry: true,
                    deletePartial: false
                )
            }
            return .accept(offset: 0)
        case 416:
            // Requested range is invalid (e.g., stale or oversized `.partial`): clear `.partial` and retry fresh.
            return .reject(message: "The download couldn't resume", retry: true, deletePartial: true)
        default:
            return .reject(message: "\(host) answered \(status)", retry: status == 429 || status >= 500, deletePartial: false)
        }
    }

    public func start() {
        if stateLock.withLock({ cancelled || finished }) { return }
        var exists = FileManager.default.fileExists(atPath: partial.path)
        written = exists ? Self.size(of: partial) : 0
        if written > file.bytes {
            try? FileManager.default.removeItem(at: partial)
            written = 0
            exists = false
        }
        if exists && written == file.bytes {
            let shouldFinish = stateLock.withLock { () -> Bool in
                guard !cancelled, !finished else { return false }
                finished = true
                return true
            }
            if shouldFinish { done(.downloaded(partial)) }
            return
        }
        var request = URLRequest(url: file.url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if written > 0 { request.setValue("bytes=\(written)-", forHTTPHeaderField: "Range") }
        #if canImport(FoundationNetworking)
        let session = SharedSessionRouter.shared.session
        let dataTask = session.dataTask(with: request)
        let shouldStart = stateLock.withLock { () -> Bool in
            guard !cancelled, !finished else { return false }
            self.task = dataTask
            SharedSessionRouter.shared.register(self, for: dataTask)
            return true
        }
        guard shouldStart else { return }
        dataTask.resume()
        #else
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = true        // offline: wait for the network instead of failing
        configuration.timeoutIntervalForRequest = 60     // no bytes for a minute: fail, then retry from here
        configuration.timeoutIntervalForResource = 7 * 24 * 3600
        configuration.urlCache = nil
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        let dataTask = session.dataTask(with: request)
        let shouldStart = stateLock.withLock { () -> Bool in
            guard !cancelled, !finished else { return false }
            self.session = session
            self.task = dataTask
            return true
        }
        guard shouldStart else {
            session.invalidateAndCancel()
            return
        }
        dataTask.resume()
        #endif
    }

    public func cancel() {
        let (currentTask, currentSession): (URLSessionDataTask?, URLSession?) = stateLock.withLock {
            cancelled = true
            return (task, session)
        }
        if let currentTask {
            currentTask.cancel()
            #if canImport(FoundationNetworking)
            SharedSessionRouter.shared.unregister(task: currentTask)
            #endif
        }
        #if !canImport(FoundationNetworking)
        currentSession?.invalidateAndCancel()
        #endif
    }

    // Hugging Face redirects to its CDN; the range and identity encoding have to come along.
    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if stateLock.withLock({ cancelled }) {
            return completionHandler(nil)
        }
        var request = request
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range = task.originalRequest?.value(forHTTPHeaderField: "Range") {
            request.setValue(range, forHTTPHeaderField: "Range")
        }
        completionHandler(request)
    }

    public func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        if stateLock.withLock({ cancelled }) { return }
        waiting()
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if stateLock.withLock({ cancelled }) {
            return completionHandler(.cancel)
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let contentRange = http?.value(forHTTPHeaderField: "Content-Range")
        let contentType = http?.value(forHTTPHeaderField: "Content-Type")
        let host = file.url.host ?? "server"
        switch Self.validateResponse(
            status: status,
            expectedContentLength: response.expectedContentLength,
            contentRange: contentRange,
            written: written,
            fileBytes: file.bytes,
            host: host,
            contentType: contentType
        ) {
        case .accept(let offset):
            written = offset
            responseStatus = status
            responseStartOffset = offset
            responseExpectedLength = response.expectedContentLength
        case .reject(let message, let retry, let deletePartial):
            if deletePartial {
                try? FileManager.default.removeItem(at: partial)
                written = 0
            }
            problem = (message, retry)
            return completionHandler(.cancel)
        }

        var opened: FileHandle?
        do {
            try FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: partial.path) {
                _ = FileManager.default.createFile(atPath: partial.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: partial)
            opened = handle
            try handle.truncate(atOffset: UInt64(written))
            try handle.seekToEnd()
            self.handle = handle
            hasher = (written == 0) ? SHA256() : nil
            completionHandler(.allow)
        } catch {
            try? opened?.close()
            problem = ("Can't save the model: \(error.localizedDescription)", false)
            completionHandler(.cancel)
        }
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if stateLock.withLock({ cancelled }) {
            dataTask.cancel()
            return
        }
        guard let handle else {
            problem = ("Can't save the model: output file is not open", false)
            dataTask.cancel()
            return
        }
        if Int64(data.count) > file.bytes - written {
            try? handle.close()
            self.handle = nil
            hasher = nil
            try? FileManager.default.removeItem(at: partial)
            written = 0
            problem = ("The download sent more bytes than expected", true)
            dataTask.cancel()
            return
        }
        do {
            try handle.write(contentsOf: data)
            written += Int64(data.count)
            hasher?.update(data: data)
        } catch {
            try? handle.close()
            self.handle = nil
            hasher = nil
            problem = ("Can't save the model: \(error.localizedDescription)", false)
            dataTask.cancel()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - reportedUptime >= 0.2 {
            reportedUptime = now
            progress(written)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        handle = nil
        #if !canImport(FoundationNetworking)
        session.finishTasksAndInvalidate()
        #endif
        var digestHex: String?
        if problem == nil && error == nil && written == file.bytes, let activeHasher = hasher {
            digestHex = activeHasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
        hasher = nil
        let shouldSuppress: Bool = stateLock.withLock {
            self.task = nil
            self.session = nil
            self.finalDigest = digestHex
            if finished { return true }
            finished = true
            return cancelled
        }
        if shouldSuppress { return }
        progress(written)
        if let problem {
            done(.failed(problem.message, retry: problem.retry))
        } else if let error {
            done(.failed(Self.describeError(error), retry: true))
        } else if written == file.bytes {
            done(.downloaded(partial))
        } else {
            // A clean EOF on an HTTP 200 with fewer bytes than expected (e.g. chunked captive portal or truncated 200)
            // would poison a subsequent `Range:` resume if left on disk. Keep partial only for valid chunked 206.
            if responseStatus == 200 && responseStartOffset == 0 {
                try? FileManager.default.removeItem(at: partial)
                written = 0
            }
            done(.failed("The download stopped early", retry: true))
        }
    }
}

#if canImport(FoundationNetworking)
/// Single shared `URLSession` for process lifetime on `FoundationNetworking` (Linux/Windows).
/// Freeing a session makes libcurl drop connections and can trigger `_MultiHandle deallocated with non-zero retain count`
/// on Debian 13 / Ubuntu 26.04, while allocating a new session per attempt leaked sessions and queues across retries.
private final class SharedSessionRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = SharedSessionRouter()

    private let lock = NSLock()
    private var handlers: [Int: FileFetcher] = [:]
    private var _session: URLSession!

    var session: URLSession { _session }

    private override init() {
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 7 * 24 * 3600
        configuration.urlCache = nil
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        _session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func register(_ fetcher: FileFetcher, for task: URLSessionDataTask) {
        lock.withLock { handlers[task.taskIdentifier] = fetcher }
    }

    func unregister(task: URLSessionTask) {
        _ = lock.withLock { handlers.removeValue(forKey: task.taskIdentifier) }
    }

    private func handler(for task: URLSessionTask) -> FileFetcher? {
        lock.withLock { handlers[task.taskIdentifier] }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if let fetcher = handler(for: task) {
            fetcher.urlSession(session, task: task, willPerformHTTPRedirection: response,
                               newRequest: request, completionHandler: completionHandler)
        } else {
            completionHandler(request)
        }
    }

    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        handler(for: task)?.urlSession(session, taskIsWaitingForConnectivity: task)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let fetcher = handler(for: dataTask) {
            fetcher.urlSession(session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
        } else {
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        handler(for: dataTask)?.urlSession(session, dataTask: dataTask, didReceive: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let fetcher = lock.withLock { handlers.removeValue(forKey: task.taskIdentifier) }
        fetcher?.urlSession(session, task: task, didCompleteWithError: error)
    }
}
#endif
