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

extension FileSystem {
    /// Normalizes a Windows path for Win32 wide APIs (`\\?\` or `\\?\UNC\`), trimming non-root trailing backslashes.
    public static func win32Path(_ path: String) -> String {
        guard !path.isEmpty else { return path }
        var native = path.replacingOccurrences(of: "/", with: "\\")
        func normalizeSegments(_ tail: Substring, preservePrefixCount: Int) -> [Substring] {
            var parts: [Substring] = []
            for segment in tail.split(separator: "\\", omittingEmptySubsequences: true) {
                if segment == "." { continue }
                if segment == ".." {
                    if parts.count > preservePrefixCount { parts.removeLast() }
                    continue
                }
                parts.append(segment)
            }
            return parts
        }
        func isDrivePrefix(_ text: Substring) -> Bool {
            guard text.count >= 2 else { return false }
            let i0 = text.startIndex
            let i1 = text.index(after: i0)
            let c0 = text[i0]
            guard ((c0 >= "A" && c0 <= "Z") || (c0 >= "a" && c0 <= "z")), text[i1] == ":" else { return false }
            if text.count == 2 { return true }
            let i2 = text.index(after: i1)
            return text[i2] == "\\"
        }
        if native.first == "\\", isDrivePrefix(native.dropFirst()) {
            native.removeFirst()
        }
        if native.count >= 8, native.prefix(8).lowercased() == "\\\\?\\unc\\" {
            let rest = native.dropFirst(8)
            let parts = normalizeSegments(rest, preservePrefixCount: 2)
            return parts.count >= 2 ? "\\\\?\\UNC\\" + parts.joined(separator: "\\") : native
        }
        if native.hasPrefix("\\\\?\\") {
            let rest = native.dropFirst(4)
            if isDrivePrefix(rest) {
                let drive = rest.prefix(2)
                let tail = rest.count > 3 ? rest.dropFirst(3) : Substring()
                let parts = normalizeSegments(tail, preservePrefixCount: 0)
                return parts.isEmpty ? "\\\\?\\\(drive)\\" : "\\\\?\\\(drive)\\" + parts.joined(separator: "\\")
            }
            var trimmed = native
            while trimmed.count > 4, trimmed.hasSuffix("\\") { trimmed.removeLast() }
            return trimmed
        }
        if native.hasPrefix("\\\\.\\") {
            var trimmed = native
            while trimmed.count > 4, trimmed.hasSuffix("\\") { trimmed.removeLast() }
            return trimmed
        }
        if native.hasPrefix("\\\\") {
            let parts = normalizeSegments(native.dropFirst(2), preservePrefixCount: 2)
            if parts.count >= 2 { return "\\\\?\\UNC\\" + parts.joined(separator: "\\") }
            var trimmed = native
            while trimmed.count > 2, trimmed.hasSuffix("\\") { trimmed.removeLast() }
            return trimmed
        }
        if isDrivePrefix(native[...]) {
            let drive = native.prefix(2)
            let tail = native.count > 3 ? native.dropFirst(3) : Substring()
            let parts = normalizeSegments(tail, preservePrefixCount: 0)
            return parts.isEmpty ? "\\\\?\\\(drive)\\" : "\\\\?\\\(drive)\\" + parts.joined(separator: "\\")
        }
        var trimmed = native
        while trimmed.count > 1, trimmed.hasSuffix("\\") { trimmed.removeLast() }
        return trimmed
    }
}

/// Cross-process advisory exclusive lock backed by a lock file (`flock` on POSIX, `LockFileEx` on Windows).
enum FileLock {
    static func withLock<T>(at url: URL, _ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(Windows)
        let native = FileSystem.win32Path(url.path)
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
            let err = GetLastError()
            throw NSError(
                domain: "DigUp.Win32",
                code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: "CreateFileW failed for lock \(url.lastPathComponent) (Win32 error \(err))"]
            )
        }
        defer { CloseHandle(handle) }
        var overlapped = OVERLAPPED()
        guard LockFileEx(handle, DWORD(LOCKFILE_EXCLUSIVE_LOCK), 0, 1, 0, &overlapped) else {
            let err = GetLastError()
            throw NSError(
                domain: "DigUp.Win32",
                code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: "LockFileEx failed for lock \(url.lastPathComponent) (Win32 error \(err))"]
            )
        }
        defer { _ = UnlockFileEx(handle, 0, 1, 0, &overlapped) }
        return try body()
        #else
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, mode_t(0o644))
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                          userInfo: [NSLocalizedDescriptionKey: "cannot open lock file \(url.path)"])
        }
        defer { _ = close(fd) }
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
        let temp = folder.appendingPathComponent(".digup-\(UUID().uuidString).tmp")
        try write(to: temp)
        var moved = false
        defer { if !moved { try? FileManager.default.removeItem(at: temp) } }
        let from = FileSystem.win32Path(temp.path)
        let to = FileSystem.win32Path(url.path)
        let flags = DWORD(MOVEFILE_REPLACE_EXISTING) | DWORD(MOVEFILE_WRITE_THROUGH)
        var lastError: DWORD = 0
        for attempt in 0..<40 {
            let ok = from.withCString(encodedAs: UTF16.self) { src in
                to.withCString(encodedAs: UTF16.self) { dst in
                    MoveFileExW(src, dst, flags)
                }
            }
            if ok {
                moved = true
                return
            }
            lastError = GetLastError()
            if lastError != DWORD(ERROR_SHARING_VIOLATION),
               lastError != DWORD(ERROR_LOCK_VIOLATION),
               lastError != DWORD(ERROR_ACCESS_DENIED) {
                break
            }
            if attempt < 39 {
                let delay = Swift.min(0.1, 0.01 * Double(attempt + 1))
                Thread.sleep(forTimeInterval: delay)
            }
        }
        throw NSError(
            domain: "DigUp.Win32",
            code: Int(lastError),
            userInfo: [NSLocalizedDescriptionKey: "MoveFileExW failed for \(url.lastPathComponent) (Win32 error \(lastError))"]
        )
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
        if let local = IntelNPUBootstrap.envValue("LOCALAPPDATA", in: environment), !local.isEmpty {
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
