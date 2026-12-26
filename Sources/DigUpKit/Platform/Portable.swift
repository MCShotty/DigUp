// What every platform shares of the platform layer: the shapes the engine asks for, and where DigUp keeps its files.
// Platform/Apple and Platform/Portable implement the same names.
import Foundation
#if os(Windows)
import WinSDK
#elseif canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A file's own facts, as the crawl records them (`FileSystem.info`).
struct FileInfo {
    let isRegular: Bool   // not a link, device or socket
    let size: Int64
    let mtime: Double     // seconds since 1970, with the fraction the file system keeps
    let inode: UInt64
    let device: UInt64
    /// A cloud placeholder whose contents would be downloaded on read (never read).
    let dataless: Bool
}

#if !canImport(Darwin)
/// Darwin's `autoreleasepool`: elsewhere there's no Objective-C runtime and nothing to drain, so the body just runs.
@discardableResult
public func autoreleasepool<Result>(invoking body: () throws -> Result) rethrows -> Result {
    try body()
}
#endif

#if os(Windows)
private func windowsNativePath(_ path: String) -> String {
    var native = path.replacingOccurrences(of: "/", with: "\\")
    if native.count >= 3, native.first == "\\",
       native[native.index(native.startIndex, offsetBy: 2)] == ":" {
        native.removeFirst()
    }
    return native
}
#endif

/// Cross-process advisory exclusive lock backed by a lock file (`flock` on POSIX, `LockFileEx` on Windows).
enum FileLock {
    static func withLock<T>(at url: URL, _ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(Windows)
        let native = windowsNativePath(url.path)
        let handle = native.withCString(encodedAs: UTF16.self) {
            CreateFileW(
                $0,
                DWORD(0x8000_0000) | DWORD(0x4000_0000),   // GENERIC_READ | GENERIC_WRITE
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(OPEN_ALWAYS),
                DWORD(FILE_ATTRIBUTE_NORMAL),
                nil
            )
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { CloseHandle(handle) }
        var overlapped = OVERLAPPED()
        guard LockFileEx(handle, DWORD(LOCKFILE_EXCLUSIVE_LOCK), 0, 1, 0, &overlapped) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { _ = UnlockFileEx(handle, 0, 1, 0, &overlapped) }
        return try body()
        #else
        guard let file = fopen(url.path, "a+") else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                          userInfo: [NSLocalizedDescriptionKey: "cannot open lock file \(url.path)"])
        }
        defer { fclose(file) }
        let fd = fileno(file)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                          userInfo: [NSLocalizedDescriptionKey: "invalid lock file descriptor for \(url.path)"])
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                          userInfo: [NSLocalizedDescriptionKey: "cannot lock \(url.path)"])
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
        #endif
    }
}

extension Data {
    /// Writes the file whole, replacing what was there, so a reader sees the old contents or the new, never half. On
    /// Windows the replace can be refused briefly while another program has the file open (error 32, a sharing
    /// violation), so the temp file is renamed into place with retries rather than truncating the destination in place.
    public func writeReplacing(_ url: URL) throws {
        #if os(Windows)
        let folder = url.deletingLastPathComponent()
        let temp = folder.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try write(to: temp)
        var moved = false
        defer { if !moved { try? FileManager.default.removeItem(at: temp) } }
        let from = windowsNativePath(temp.path)
        let to = windowsNativePath(url.path)
        let flags = DWORD(MOVEFILE_REPLACE_EXISTING) | DWORD(MOVEFILE_WRITE_THROUGH)
        for _ in 0..<20 {
            let ok = from.withCString(encodedAs: UTF16.self) { src in
                to.withCString(encodedAs: UTF16.self) { dst in
                    MoveFileExW(src, dst, flags)
                }
            }
            if ok {
                moved = true
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw CocoaError(.fileWriteUnknown)
        #else
        try write(to: url, options: .atomic)
        #endif
    }
}

/// Where DigUp keeps its own files on each OS: the model and the index.
public enum AppPaths {
    /// macOS: ~/Library/Application Support/DigUp. Windows: %LOCALAPPDATA%\DigUp. Linux: $XDG_DATA_HOME/digup, or
    /// ~/.local/share/digup.
    public static var applicationSupport: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let environment = ProcessInfo.processInfo.environment
        #if os(macOS)
        return home.appendingPathComponent("Library/Application Support/DigUp")
        #elseif os(Windows)
        if let local = environment["LOCALAPPDATA"], !local.isEmpty {
            return URL(fileURLWithPath: local).appendingPathComponent("DigUp")
        }
        return home.appendingPathComponent("AppData/Local/DigUp")
        #else
        if let data = environment["XDG_DATA_HOME"], !data.isEmpty {
            return URL(fileURLWithPath: data).appendingPathComponent("digup")
        }
        return home.appendingPathComponent(".local/share/digup")
        #endif
    }

    /// The default index folder (".noindex" keeps Spotlight out of it on a Mac).
    public static var defaultIndex: URL {
        #if os(macOS)
        return applicationSupport.appendingPathComponent("index.noindex")
        #else
        return applicationSupport.appendingPathComponent("index")
        #endif
    }
}
