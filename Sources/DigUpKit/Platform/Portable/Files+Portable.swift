// File kinds and the file system on Linux and Windows: by extension and POSIX calls, where macOS has Uniform Type
// Identifiers, the screenshot xattr and iCloud placeholders (Platform/Apple).
#if !canImport(UniformTypeIdentifiers)
import Foundation
#if canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

extension Rules {
    /// What macOS gets from the type system, as extension sets. RAW pictures, which nothing here decodes yet, are still
    /// images: they fail with a note that says so, rather than vanish.
    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "jpe", "jfif", "png", "gif", "bmp", "tif", "tiff", "webp", "heic", "heif", "avif", "psd", "tga",
        "pnm", "ppm", "pgm", "cr2", "nef", "arw", "dng", "raf", "orf", "rw2",
    ]
    static let audioExtensions: Set<String> = [
        "mp3", "m4a", "m4b", "aac", "wav", "wave", "flac", "ogg", "oga", "opus", "aiff", "aif", "wma", "amr", "caf", "mka",
    ]
    static let videoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "wmv", "flv", "3gp", "3g2", "mpg", "mpeg", "m2v", "ogv", "mxf",
    ]

    /// `classify` as on macOS, by extension (for files with one, macOS's types come from the extension too).
    static func classify(_ url: URL, values: URLResourceValues?, options: IndexOptions) -> Classification {
        // Before type sniffing or any content reads, in every indexing mode.
        if isSecret(url.lastPathComponent) { return .skip("key or password file") }
        let ext = url.pathExtension.lowercased()
        if options.excludedExtensions.contains(ext) { return .skip("excluded type") }
        if protectedExtensions.contains(ext) { return .skip("copy-protected") }
        // .ts / .mts are usually TypeScript. Only a real transport stream is video.
        if ext == "ts" || ext == "mts" || ext == "m2ts" {
            // The look inside would download a cloud placeholder; the crawl leaves placeholders alone anyway.
            if FileSystem.info(of: url.path)?.dataless == true { return .skip("in the cloud, not downloaded") }
            if isMPEGTransportStream(url) { return .index(.video) }
            return options.includeCode ? .index(.doc) : .skip("code or data file")
        }
        if docExtensions.contains(ext) { return .index(.doc) }
        if codeExtensions.contains(ext) || sourceExtensions.contains(ext) {
            return options.includeCode ? .index(.doc) : .skip("code or data file")
        }
        if ext == "pdf" { return .index(.pdf) }
        if imageExtensions.contains(ext) { return .index(isScreenshot(url) ? .screenshot : .image) }
        if videoExtensions.contains(ext) { return .index(.video) }
        if audioExtensions.contains(ext) { return .index(.audio) }
        return .ignore
    }

    /// Only macOS marks screenshots; elsewhere their names tell (`screenshotPrefixes` covers Snipping Tool, Win+PrtScn,
    /// GNOME and KDE: they all start with "Screenshot").
    static func hasScreenshotMarker(_ url: URL) -> Bool { false }
}

enum FileSystem {
    /// What the crawl asks of each URL.
    static let crawlKeys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey]

    /// Mac bundles that may sit on a shared or copied disk (an app, a Photos library): skipped whole here too, by name,
    /// since nothing else knows them as one thing.
    static let packageExtensions: Set<String> = [
        "app", "framework", "bundle", "plugin", "appex", "xpc", "kext", "xcodeproj", "xcworkspace", "playground",
        "photoslibrary", "musiclibrary", "tvlibrary", "imovielibrary", "fcpbundle", "logicx", "band", "pkg", "dmg",
    ]
    static func isPackage(_ url: URL, _ values: URLResourceValues?) -> Bool {
        (values?.isDirectory ?? url.hasDirectoryPath) && packageExtensions.contains(url.pathExtension.lowercased())
    }

    /// Normalizes a Windows path for Win32 wide APIs (`\\?\` or `\\?\UNC\`), trimming non-root trailing backslashes.
    static func win32Path(_ path: String) -> String {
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

    /// Wildcard search pattern for `FindFirstFileExW`, avoiding double backslashes on drive roots (`\\?\C:\*`).
    static func win32SearchPattern(_ folder: String) -> String {
        let base = win32Path(folder)
        return base.hasSuffix("\\") ? base + "*" : base + "\\*"
    }

    /// Windows reparse-point link check: any name-surrogate reparse tag (bit `0x2000_0000`: symlinks, junctions,
    /// WSL symlinks, container links) or App Execution Alias (`IO_REPARSE_TAG_APPEXECLINK = 0x8000_001B`).
    /// OneDrive cloud placeholders (`0x9000_*`) do not set `0x2000_0000` and are not treated as links.
    static func isReparseLink(attributes: UInt32, tag: UInt32) -> Bool {
        (attributes & 0x0000_0400) != 0 && ((tag & 0x2000_0000) != 0 || tag == 0x8000_001B)
    }

    /// Converts Windows FILETIME (100 ns ticks since 1601-01-01) to Unix seconds with `Int64` epoch subtraction first.
    static func unixTime(fileTimeTicks ticks: Int64) -> Double {
        let epoch: Int64 = 116_444_736_000_000_000
        let (diff, overflow) = ticks.subtractingReportingOverflow(epoch)
        if overflow { return (Double(ticks) - Double(epoch)) / 10_000_000 }
        return Double(diff) / 10_000_000
    }

    #if os(Windows)
    /// The file's own facts, without following a link. OneDrive's Files On-Demand placeholders are `dataless` (their
    /// attributes say the contents would be downloaded on read, or on open), and they're never opened here.
    static func info(of path: String) -> FileInfo? {
        let native = win32Path(path)
        var found = WIN32_FIND_DATAW()
        let search = native.withCString(encodedAs: UTF16.self) {
            FindFirstFileExW($0, FindExInfoBasic, &found, FindExSearchNameMatch, nil, 0)
        }
        guard let search, search != INVALID_HANDLE_VALUE else {
            // FindFirstFileExW always fails on volume roots (`\\?\C:\`) and UNC share roots; fall back to attributes.
            var attrs = WIN32_FILE_ATTRIBUTE_DATA()
            let ok = native.withCString(encodedAs: UTF16.self) {
                GetFileAttributesExW($0, GetFileExInfoStandard, &attrs)
            }
            guard ok else { return nil }
            let attributes = attrs.dwFileAttributes
            let isRegular = attributes & DWORD(FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_DEVICE | FILE_ATTRIBUTE_REPARSE_POINT) == 0
            let dataless = attributes & (0x0040_0000 | 0x0004_0000 | DWORD(FILE_ATTRIBUTE_OFFLINE)) != 0
            let ticks = Int64(bitPattern: UInt64(attrs.ftLastWriteTime.dwHighDateTime) << 32 | UInt64(attrs.ftLastWriteTime.dwLowDateTime))
            return FileInfo(isRegular: isRegular,
                            size: Int64(attrs.nFileSizeHigh) << 32 | Int64(attrs.nFileSizeLow),
                            mtime: unixTime(fileTimeTicks: ticks),
                            inode: 0, device: 0, dataless: dataless)
        }
        FindClose(search)
        let attributes = found.dwFileAttributes
        let link = isReparseLink(attributes: UInt32(attributes), tag: UInt32(found.dwReserved0))
        let isRegular = attributes & DWORD(FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_DEVICE) == 0 && !link
        // FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS, FILE_ATTRIBUTE_RECALL_ON_OPEN, FILE_ATTRIBUTE_OFFLINE
        let dataless = attributes & (0x0040_0000 | 0x0004_0000 | DWORD(FILE_ATTRIBUTE_OFFLINE)) != 0
        let ticks = Int64(bitPattern: UInt64(found.ftLastWriteTime.dwHighDateTime) << 32 | UInt64(found.ftLastWriteTime.dwLowDateTime))
        // The file's id on its volume stands in for the inode: it's what lets a moved file keep its vectors.
        var (inode, device): (UInt64, UInt64) = (0, 0)
        if isRegular, !dataless {
            let handle = native.withCString(encodedAs: UTF16.self) {
                CreateFileW($0, 0, DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE), nil,
                            DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT), nil)
            }
            if let handle, handle != INVALID_HANDLE_VALUE {
                var file = BY_HANDLE_FILE_INFORMATION()
                if GetFileInformationByHandle(handle, &file) {
                    inode = UInt64(file.nFileIndexHigh) << 32 | UInt64(file.nFileIndexLow)
                    device = UInt64(file.dwVolumeSerialNumber)
                }
                CloseHandle(handle)
            }
        }
        return FileInfo(isRegular: isRegular, size: Int64(found.nFileSizeHigh) << 32 | Int64(found.nFileSizeLow),
                        mtime: unixTime(fileTimeTicks: ticks),
                        inode: inode, device: device, dataless: dataless)
    }
    #else
    /// The file's own facts, without following a link.
    static func info(of path: String) -> FileInfo? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return FileInfo(isRegular: (UInt32(info.st_mode) & UInt32(S_IFMT)) == UInt32(S_IFREG),
                        size: Int64(info.st_size),
                        mtime: Double(info.st_mtim.tv_sec) + Double(info.st_mtim.tv_nsec) / 1e9,
                        inode: UInt64(info.st_ino), device: UInt64(info.st_dev), dataless: false)
    }
    #endif

    #if os(Windows)
    /// The crawl's walk of a folder. Foundation's enumerator on Windows skips the wrong folder's contents after
    /// `skipDescendants()` (2026-10-11, Swift 6.4: skipping one folder emptied a sibling that came before it), so the walk
    /// is `DirectoryWalk` here.
    static func walk(_ root: URL) -> DirectoryWalk? { DirectoryWalk(root) }
    #endif

    /// Evaluates Windows `FindFirstFileExW` + `GetFileAttributesW` results for `canList`. Empty drive roots (`E:\`)
    /// and empty UNC shares have no `.`/`..` entries so `FindFirstFileExW` returns `INVALID_HANDLE_VALUE` with
    /// `ERROR_FILE_NOT_FOUND` (2) or `ERROR_NO_MORE_FILES` (18); treat those as listable directories when
    /// `GetFileAttributesW` succeeds (`!= INVALID_FILE_ATTRIBUTES`) with `FILE_ATTRIBUTE_DIRECTORY`.
    static func canListWindowsResult(findSucceeded: Bool, lastError: UInt32, attributes: UInt32) -> Bool {
        if findSucceeded { return true }
        guard lastError == 2 || lastError == 18 else { return false } // ERROR_FILE_NOT_FOUND, ERROR_NO_MORE_FILES
        return attributes != UInt32.max && (attributes & 0x0000_0010) != 0 // != INVALID_FILE_ATTRIBUTES, FILE_ATTRIBUTE_DIRECTORY
    }

    /// The folder opens for listing. Cheaper than listing it: a cloud folder's top level can hold thousands of entries.
    static func canList(_ path: String) -> Bool {
        #if os(Windows)
        let pattern = win32SearchPattern(path)
        var found = WIN32_FIND_DATAW()
        let search = pattern.withCString(encodedAs: UTF16.self) {
            FindFirstFileExW($0, FindExInfoBasic, &found, FindExSearchNameMatch, nil, 0)
        }
        if let search, search != INVALID_HANDLE_VALUE {
            FindClose(search)
            return true
        }
        let err = UInt32(GetLastError())
        guard err == 2 || err == 18 else { return false }
        let native = win32Path(path)
        let attrs = native.withCString(encodedAs: UTF16.self) { GetFileAttributesW($0) }
        return canListWindowsResult(findSucceeded: false, lastError: err, attributes: UInt32(attrs))
        #else
        guard let dir = opendir(path) else { return false }
        closedir(dir)
        return true
        #endif
    }

    /// git on PATH; none → everything in a folder counts, as on a Mac without it.
    static let git: String? = executable("git")

    /// A program's file name here: "ffmpeg.exe" on Windows.
    static func program(_ name: String) -> String {
        #if os(Windows)
        return name + ".exe"
        #else
        return name
        #endif
    }

    /// True only for an executable file, never for an executable directory.
    static func isExecutableRegularFile(atPath path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    /// `name` on PATH.
    static func executable(_ name: String) -> String? {
        #if os(Windows)
        // Windows calls it "Path", and names are case-insensitive.
        let path = ProcessInfo.processInfo.environment.first {
            $0.key.uppercased() == "PATH" && !$0.value.isEmpty
        }?.value ?? ""
        let separator: Character = ";"
        #else
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin"
        let separator: Character = ":"
        #endif
        return executable(name, inPath: path, separator: separator)
    }

    static func executable(_ name: String, inPath path: String, separator: Character) -> String? {
        let binary = program(name)
        for rawFolder in path.split(separator: separator) where !rawFolder.isEmpty {
            var folder = String(rawFolder)
            if folder.hasPrefix("\"") { folder.removeFirst() }
            if folder.hasSuffix("\"") { folder.removeLast() }
            while folder.count > 1, folder.hasSuffix("/") || folder.hasSuffix("\\") {
                if folder.count == 3, folder.dropFirst().hasPrefix(":\\") || folder.dropFirst().hasPrefix(":/") { break }
                folder.removeLast()
            }
            guard !folder.isEmpty else { continue }
            let joiner = folder.hasSuffix("/") || folder.hasSuffix("\\") ? "" : "/"
            let candidate = "\(folder)\(joiner)\(binary)"
            if isExecutableRegularFile(atPath: candidate) { return candidate }
        }
        return nil
    }
}

#if os(Windows)
/// A depth-first walk with FileManager's enumerator's shape (`nextObject`, `skipDescendants`), where skipping leaves out
/// exactly the folder just returned. Hidden files (the attribute, or a name starting with a dot, as on a Mac) are left
/// out, and folders that can't be read are passed over.
///
/// Uses batched `GetFileInformationByHandleEx(FileIdBothDirectoryInfo)` (64 KB buffer, zero admin privileges) to fetch
/// names, sizes, mtimes, attributes and 64-bit NTFS `FileId`s in ~2 kernel calls per directory, falling back to
/// `FindFirstFileExW(..., FIND_FIRST_EX_LARGE_FETCH)` on filesystems that don't support `FileIdBothDirectoryInfo`.
final class DirectoryWalk {
    private struct Entry {
        let url: URL
        let info: FileInfo?
    }

    private static let batchBufferSize = 64 * 1024
    private let batchBuffer: UnsafeMutableRawPointer
    private var pending: [Entry]   // what's next, last first
    private var opened: URL?       // the folder just returned: its contents come next, unless skipped
    private(set) var currentInfo: FileInfo?

    init(_ root: URL) {
        batchBuffer = UnsafeMutableRawPointer.allocate(byteCount: Self.batchBufferSize, alignment: 8)
        pending = []
        pending = contents(of: root).reversed()
    }

    deinit {
        batchBuffer.deallocate()
    }

    func nextObject() -> Any? {
        if let folder = opened {
            pending += contents(of: folder).reversed()
            opened = nil
        }
        guard let next = pending.popLast() else {
            currentInfo = nil
            return nil
        }
        if next.url.hasDirectoryPath { opened = next.url }
        currentInfo = next.info
        return next.url
    }

    func skipDescendants() { opened = nil }

    private func contents(of folder: URL) -> [Entry] {
        if let batched = contentsBatched(of: folder) {
            return batched
        }
        return contentsFindFirst(of: folder)
    }

    private func contentsBatched(of folder: URL) -> [Entry]? {
        let native = FileSystem.win32Path(folder.path)
        let handle = native.withCString(encodedAs: UTF16.self) {
            CreateFileW(
                $0,
                DWORD(0x0001), // FILE_LIST_DIRECTORY
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(OPEN_EXISTING),
                DWORD(FILE_FLAG_BACKUP_SEMANTICS),
                nil
            )
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else { return nil }
        defer { CloseHandle(handle) }

        var volInfo = BY_HANDLE_FILE_INFORMATION()
        let device: UInt64 = GetFileInformationByHandle(handle, &volInfo) ? UInt64(volInfo.dwVolumeSerialNumber) : 0

        let bufferSize = Self.batchBufferSize
        let recordSize = MemoryLayout<FILE_ID_BOTH_DIR_INFO>.size
        guard let nameOffset = MemoryLayout<FILE_ID_BOTH_DIR_INFO>.offset(of: \.FileName),
              recordSize <= bufferSize else { return nil }

        var entries: [Entry] = []
        var gotAnyBatch = false
        let datalessMask: DWORD = 0x0040_0000 | 0x0004_0000 | DWORD(FILE_ATTRIBUTE_OFFLINE)

        while true {
            let ok = GetFileInformationByHandleEx(handle, FileIdBothDirectoryInfo, batchBuffer, DWORD(bufferSize))
            if !ok {
                let err = GetLastError()
                if err == DWORD(18) || (!gotAnyBatch && err == DWORD(2)) { // ERROR_NO_MORE_FILES, ERROR_FILE_NOT_FOUND
                    return entries
                }
                return nil
            }
            gotAnyBatch = true
            var offset = 0
            while true {
                guard (offset & 7) == 0, offset <= bufferSize - recordSize else { return nil }
                let ptr = batchBuffer.advanced(by: offset)
                let rec = ptr.loadUnaligned(as: FILE_ID_BOTH_DIR_INFO.self)
                let nameBytes = Int(clamping: rec.FileNameLength)
                let nameUnits = nameBytes / MemoryLayout<WCHAR>.stride
                let remainingForName = bufferSize - offset - nameOffset
                if nameUnits > 0, nameBytes <= remainingForName {
                    let name = withUnsafeTemporaryAllocation(of: WCHAR.self, capacity: nameUnits) { buffer in
                        let byteCount = nameUnits * MemoryLayout<WCHAR>.stride
                        UnsafeMutableRawBufferPointer(buffer).copyMemory(
                            from: UnsafeRawBufferPointer(start: ptr.advanced(by: nameOffset), count: byteCount)
                        )
                        return String(decoding: buffer, as: UTF16.self)
                    }
                    let attributes = rec.FileAttributes
                    if !name.hasPrefix(".") && (attributes & DWORD(FILE_ATTRIBUTE_HIDDEN)) == 0 {
                        let link = FileSystem.isReparseLink(attributes: UInt32(attributes), tag: UInt32(rec.EaSize))
                        let directory = (attributes & DWORD(FILE_ATTRIBUTE_DIRECTORY)) != 0
                        if !(directory && link) {
                            let url = folder.appendingPathComponent(name, isDirectory: directory)
                            let info: FileInfo?
                            if directory {
                                info = nil
                            } else {
                                let isRegular = (attributes & DWORD(FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_DEVICE)) == 0 && !link
                                let dataless = (attributes & datalessMask) != 0
                                let mtime = FileSystem.unixTime(fileTimeTicks: rec.LastWriteTime.QuadPart)
                                let inode = UInt64(bitPattern: rec.FileId.QuadPart)
                                info = FileInfo(
                                    isRegular: isRegular,
                                    size: rec.EndOfFile.QuadPart,
                                    mtime: mtime,
                                    inode: inode,
                                    device: device,
                                    dataless: dataless
                                )
                            }
                            entries.append(Entry(url: url, info: info))
                        }
                    }
                }
                if rec.NextEntryOffset == 0 { break }
                let step = Int(clamping: rec.NextEntryOffset)
                guard step > 0, step <= bufferSize - offset else { return nil }
                offset += step
            }
        }
    }

    private func contentsFindFirst(of folder: URL) -> [Entry] {
        // Even asking Foundation only for directory/hidden flags reads the file size internally and can
        // trap when its low DWORD does not fit Int32 (swift-foundation#2096). Keep the whole walk native.
        let pattern = FileSystem.win32SearchPattern(folder.path)
        var found = WIN32_FIND_DATAW()
        let largeFetch: DWORD = 0x0000_0002 // FIND_FIRST_EX_LARGE_FETCH
        let search = pattern.withCString(encodedAs: UTF16.self) {
            FindFirstFileExW($0, FindExInfoBasic, &found, FindExSearchNameMatch, nil, largeFetch)
        }
        guard let search, search != INVALID_HANDLE_VALUE else { return [] }
        defer { FindClose(search) }
        var entries: [Entry] = []
        repeat {
            let name = withUnsafePointer(to: &found.cFileName) {
                $0.withMemoryRebound(to: WCHAR.self, capacity: Int(MAX_PATH)) {
                    String(decodingCString: $0, as: UTF16.self)
                }
            }
            let attributes = found.dwFileAttributes
            if name.hasPrefix(".") || attributes & DWORD(FILE_ATTRIBUTE_HIDDEN) != 0 { continue }
            // Do not walk directory symlinks, junctions, or other name-surrogate reparse points.
            let link = FileSystem.isReparseLink(attributes: UInt32(attributes), tag: UInt32(found.dwReserved0))
            let directory = attributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0
            if directory && link { continue }
            let info: FileInfo?
            if directory {
                info = nil
            } else {
                let isRegular = (attributes & DWORD(FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_DEVICE)) == 0 && !link
                let dataless = (attributes & (0x0040_0000 | 0x0004_0000 | DWORD(FILE_ATTRIBUTE_OFFLINE))) != 0
                let ticks = Int64(bitPattern: UInt64(found.ftLastWriteTime.dwHighDateTime) << 32 | UInt64(found.ftLastWriteTime.dwLowDateTime))
                info = FileInfo(
                    isRegular: isRegular,
                    size: Int64(found.nFileSizeHigh) << 32 | Int64(found.nFileSizeLow),
                    mtime: FileSystem.unixTime(fileTimeTicks: ticks),
                    inode: 0,
                    device: 0,
                    dataless: dataless
                )
            }
            entries.append(Entry(url: folder.appendingPathComponent(name, isDirectory: directory), info: info))
        } while FindNextFileW(search, &found)
        return entries
    }
}
#endif
#endif
