import CoreServices
import DigUpKit
import Foundation

/// File-level FSEvents on the chosen folders. Reports which paths changed, a batch at a time; the engine debounces
/// and syncs. Costs nothing while nothing changes (no polling), and hidden files (.DS_Store, editors' temp files)
/// inside the watched folders are ignored, since browsing a folder in Finder writes those.
nonisolated final class FolderWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let watchedRoots: [String]
    private let handler: @Sendable ([Change]) -> Void

    /// A path that changed, and whether it's a folder.
    struct Change: Sendable {
        let path: String
        let isFolder: Bool
    }

    init?(paths: [String], latency: TimeInterval, queue: DispatchQueue,
          handler: @escaping @Sendable ([Change]) -> Void) {
        self.handler = handler
        let spellings = Set(paths.flatMap { [Self.normalizePath($0),
                                             Self.normalizePath(FolderSelection.realPath($0))] })
        watchedRoots = spellings.sorted { $0.count > $1.count }
        guard !paths.isEmpty else { return nil }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagNoDefer
        guard let stream = FSEventStreamCreate(kCFAllocatorDefault, folderWatcherCallback, &context,
                                               paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                               latency, FSEventStreamCreateFlags(flags)) else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            return nil
        }
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    /// Trims trailing slashes while preserving root `"/"`.
    static func normalizePath(_ path: String) -> String {
        var result = path
        while result.count > 1, result.hasSuffix("/") { result.removeLast() }
        return result
    }

    /// Strips the longest matching root prefix (normalized) so dot/noise filters check only components inside the root.
    static func relativePath(of path: String, under roots: [String]) -> Substring {
        let normalized = Self.normalizePath(path)
        for root in roots {
            if normalized == root { return ""[...] }
            let prefix = root == "/" ? "/" : root + "/"
            if normalized.hasPrefix(prefix) { return normalized.dropFirst(prefix.count) }
        }
        return normalized[...]
    }

    fileprivate func received(_ changes: [Change]) {
        let relevant = changes.filter { change in
            !Self.relativePath(of: change.path, under: watchedRoots).split(separator: "/").contains { $0.hasPrefix(".") }
        }
        if !relevant.isEmpty { handler(relevant) }
    }
}

private nonisolated func folderWatcherCallback(
    _ stream: ConstFSEventStreamRef, _ info: UnsafeMutableRawPointer?, _ count: Int,
    _ paths: UnsafeMutableRawPointer, _ flags: UnsafePointer<FSEventStreamEventFlags>,
    _ ids: UnsafePointer<FSEventStreamEventId>
) {
    guard let info else { return }
    let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
    let list = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
    watcher.received(list.enumerated().map { index, path in
        FolderWatcher.Change(path: path,
                             isFolder: flags[index] & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir) != 0)
    })
}
