import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Which folders DigUp searches: the folders you chose, minus the folders you skipped inside them. A skip applies
/// inside the chosen folders that contain it, and a chosen folder is searched whole even inside a skipped one (skip
/// Downloads/Media, still choose Downloads/Media/Courses). The crawler, the search filter and the folder lists in
/// onboarding and Settings all follow this rule.
///
/// The folder lists show folders with one level of their subfolders, each with a checkbox. A subfolder can be searched
/// without the rest of its folder (it's chosen on its own), or left out of a folder that's searched (it's skipped).
/// A folder the walk never enters from above (hidden, `.noindex`, a developer folder) isn't searched by the folder
/// holding it, so choosing it on its own keeps it (`reaches`).
public struct FolderSelection: Equatable, Sendable {
    /// A folder's checkbox: all of it, some of its subfolders, or none.
    public enum Mark: Sendable {
        case on, mixed, off
    }

    /// Precompiled folder/skip matcher caching root/skip spellings and macOS `~/Library` paths so search-as-you-type
    /// filtering executes without issuing `realpath()` or `stat()` on every hit.
    public struct Matcher: Sendable {
        private struct CompiledRoot: Sendable {
            let forms: [String]
            let activeSkips: [String]
        }

        private let roots: [CompiledRoot]
        private let library: String
        private let realLibrary: String

        public init(folders: [String], skipped: [String]) {
            self.init(folders: folders, skipped: skipped,
                      home: FileManager.default.homeDirectoryForCurrentUser.path)
        }

        init(folders: [String], skipped: [String], home: String) {
            let skipForms = skipped.map(FolderSelection.spellings(of:))
            self.roots = folders.map { folder in
                let folderForms = FolderSelection.spellings(of: folder)
                var activeSkips: [String] = []
                for sForms in skipForms {
                    let inside = folderForms.contains { f in sForms.contains { s in FolderSelection.isInsideNormalized(s, f) } }
                    if inside { activeSkips.append(contentsOf: sForms) }
                }
                return CompiledRoot(forms: folderForms, activeSkips: activeSkips)
            }
            #if os(macOS)
            let normHome = FolderSelection.normalizedPath(home)
            self.library = normHome.isEmpty ? "" : normHome + "/Library"
            let realHome = normHome.isEmpty ? "" : FolderSelection.normalizedPath(FolderSelection.realPath(normHome))
            self.realLibrary = realHome.isEmpty ? "" : realHome + "/Library"
            #else
            self.library = ""
            self.realLibrary = ""
            #endif
        }

        public func isSearched(_ path: String, isFile: Bool = false) -> Bool {
            let normPath = FolderSelection.normalizedPath(path)
            for root in roots {
                let reached = root.forms.contains { f in
                    FolderSelection.sameNormalizedPath(normPath, f)
                        || FolderSelection.reachesNormalized(normPath, from: f, isFile: isFile,
                                                             library: library, realLibrary: realLibrary)
                }
                guard reached else { continue }
                let isSkipped = root.activeSkips.contains { s in
                    FolderSelection.sameNormalizedPath(normPath, s)
                        || FolderSelection.isInsideNormalized(normPath, s)
                }
                if !isSkipped { return true }
            }
            return false
        }
    }

    public private(set) var chosen: [String]
    public private(set) var skipped: [String]
    /// Folders already searched (when Settings adds more): whatever is clicked, they stay.
    public let kept: [String]

    public init(chosen: [String] = [], skipped: [String] = [], kept: [String] = []) {
        self.chosen = Self.unique(chosen)
        self.skipped = Self.unique(skipped)
        self.kept = Self.unique(kept)
    }

    /// Whether `path` (a folder or a file) is searched.
    public func isSearched(_ path: String) -> Bool {
        Self.isSearched(path, folders: kept + chosen, skipped: skipped)
    }

    public static func isSearched(_ path: String, folders: [String], skipped: [String]) -> Bool {
        isSearched(path, folders: folders, skipped: skipped, isFile: nil)
    }

    static func isSearched(_ path: String, folders: [String], skipped: [String], isFile: Bool?,
                           home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> Bool {
        let pathForms = spellings(of: path)
        let skipForms = skipped.map(spellings(of:))
        return folders.contains { folder in
            let folderForms = spellings(of: folder)
            let reached = folderForms.contains { f in
                pathForms.contains { p in sameNormalizedPath(p, f) || reaches(p, from: f, home: home, isFile: isFile) }
            }
            guard reached else { return false }
            return !skipForms.contains { sForms in
                let skipInsideFolder = folderForms.contains { f in
                    sForms.contains { s in isInsideNormalized(s, f) }
                }
                guard skipInsideFolder else { return false }
                return sForms.contains { s in
                    pathForms.contains { p in sameNormalizedPath(p, s) || isInsideNormalized(p, s) }
                }
            }
        }
    }

    /// Whether a walk of `folder` gets to `path`: inside it, with no hidden, `.noindex`, developer folder, or (on
    /// macOS) `~/Library` on the way. The crawl never enters those from above (`Rules.isWalked`); chosen on their own
    /// they're read whole.
    public static func reaches(_ path: String, from folder: String) -> Bool {
        reaches(path, from: folder, home: FileManager.default.homeDirectoryForCurrentUser.path, isFile: nil)
    }

    static func reaches(_ path: String, from folder: String, home: String, isFile: Bool? = nil) -> Bool {
        let normPath = normalizedPath(path)
        let normFolder = normalizedPath(folder)
        guard isInsideNormalized(normPath, normFolder) else { return false }
        let lastIsFile: Bool
        if let isFile {
            lastIsFile = isFile
        } else {
            var isDir: ObjCBool = false
            lastIsFile = FileManager.default.fileExists(atPath: normPath, isDirectory: &isDir) && !isDir.boolValue
        }
        #if os(macOS)
        let normHome = normalizedPath(home)
        let library = normHome.isEmpty ? "" : normHome + "/Library"
        let realHome = normHome.isEmpty ? "" : normalizedPath(realPath(normHome))
        let realLibrary = realHome.isEmpty ? "" : realHome + "/Library"
        #else
        let library = ""
        let realLibrary = ""
        #endif
        return reachesNormalized(normPath, from: normFolder, isFile: lastIsFile, library: library, realLibrary: realLibrary)
    }

    private static func reachesNormalized(_ normPath: String, from normFolder: String, isFile lastIsFile: Bool,
                                          library: String, realLibrary: String) -> Bool {
        guard isInsideNormalized(normPath, normFolder) else { return false }
        let drop = normFolder.hasSuffix("/") ? normFolder.count : normFolder.count + 1
        let rest = normPath.dropFirst(drop)
        let parts = rest.split(separator: "/")
        var current = normFolder
        for (index, part) in parts.enumerated() {
            let name = String(part)
            if name.hasPrefix(".") { return false }
            let isFileBasename = lastIsFile && index == parts.count - 1
            if !isFileBasename {
                if name.hasSuffix(".noindex") || Rules.skippedFolderNames.contains(name) { return false }
                current = current == "/" ? "/" + name : (current.hasSuffix("/") ? current + name : current + "/" + name)
                #if os(macOS)
                if !library.isEmpty, sameNormalizedPath(current, library) || sameNormalizedPath(current, realLibrary) {
                    return false
                }
                #endif
            }
        }
        return true
    }

    /// The closest chosen (or kept) folder that searches `path`.
    public func searchedAs(_ path: String) -> String? {
        let pathForms = Self.spellings(of: path)
        return (kept + chosen).filter { folder in
            let folderForms = Self.spellings(of: folder)
            let contains = folderForms.contains { f in
                pathForms.contains { p in Self.sameNormalizedPath(p, f) || Self.isInsideNormalized(p, f) }
            }
            return contains && Self.isSearched(path, folders: [folder], skipped: skipped)
        }.max { Self.normalizedPath($0).count < Self.normalizedPath($1).count }
    }

    /// What the indexer gets: kept and chosen folders, without those another one already searches whole.
    public var folders: [String] {
        let all = Self.unique(kept + chosen)
        var deduped: [(path: String, forms: [String], real: String)] = []
        for path in all {
            let myForms = Self.spellings(of: path)
            let myReal = Self.normalizedPath(Self.realPath(Self.normalizedPath(path)))
            let duplicate = deduped.contains { existing in
                myForms.contains { f in existing.forms.contains { o in Self.sameNormalizedPath(o, f) } }
            }
            if !duplicate { deduped.append((path, myForms, myReal)) }
        }
        return deduped.filter { entry in
            !deduped.contains { other in
                let same = entry.forms.contains { f in other.forms.contains { o in Self.sameNormalizedPath(o, f) } }
                guard !same else { return false }
                // Crawler never follows directory symlinks, so a chosen symlink whose real target lives outside
                // `other`'s real path is not covered by walking `other`.
                guard Self.isInsideNormalized(entry.real, other.real) else { return false }
                return Self.isSearched(entry.path, folders: [other.path], skipped: skipped, isFile: false)
            }
        }.map(\.path)
    }

    /// The skips that leave something out (inside a folder that's searched).
    public var effectiveSkips: [String] {
        let folderForms = self.folders.map(Self.spellings(of:))
        return skipped.filter { skip in
            let skipForms = Self.spellings(of: skip)
            return folderForms.contains { fForms in
                skipForms.contains { s in fForms.contains { f in Self.isInsideNormalized(s, f) } }
            }
        }
    }

    /// A folder's checkbox: mixed when some of its subfolders are skipped (it's searched) or chosen (it isn't).
    /// Deeper choices don't show here; the folder lists name them.
    public func mark(_ folder: String) -> Mark {
        if isSearched(folder) {
            return skipped.contains { Self.samePath(Self.parent($0), folder) && !isSearched($0) } ? .mixed : .on
        }
        return (kept + chosen).contains { Self.samePath(Self.parent($0), folder) } ? .mixed : .off
    }

    /// Checks or unchecks a folder and its subfolders: all of it, or none of it.
    public mutating func setFolder(_ folder: String, on: Bool) {
        skipped.removeAll { Self.samePath(Self.parent($0), folder) }
        chosen.removeAll { Self.samePath(Self.parent($0), folder) }
        setSubfolder(folder, on: on)
    }

    /// Checks or unchecks one folder, leaving the choices inside it as they are.
    public mutating func setSubfolder(_ folder: String, on: Bool) {
        if on {
            skipped.removeAll { Self.samePath($0, folder) }
            if !isSearched(folder) { chosen.append(folder) }
        } else {
            chosen.removeAll { Self.samePath($0, folder) }
            if isSearched(folder) { skipped.append(folder) }
        }
    }

    /// Stops skipping `folder` (without choosing it).
    public mutating func unskip(_ folder: String) {
        skipped.removeAll { Self.samePath($0, folder) }
    }

    /// True when `path` is absolute on the target platform: POSIX `/...`, or on Windows `/...`, `\\...` (UNC/`\\?\`),
    /// or drive-qualified `<letter>:\...` / `<letter>:/...` (rejecting drive-relative paths such as `C:foo.txt`).
    public static func isAbsolutePath(_ path: String, isWindows: Bool = {
        #if os(Windows)
        return true
        #else
        return false
        #endif
    }()) -> Bool {
        if path.hasPrefix("/") { return true }
        if isWindows {
            if path.hasPrefix("\\\\") { return true }
            if path.count >= 3 {
                let i0 = path.startIndex
                let i1 = path.index(after: i0)
                let i2 = path.index(after: i1)
                let drive = path[i0]
                let isDriveLetter = (drive >= "A" && drive <= "Z") || (drive >= "a" && drive <= "z")
                if isDriveLetter && path[i1] == ":" && (path[i2] == "\\" || path[i2] == "/") {
                    return true
                }
            }
        }
        return false
    }

    /// Normalizes separators (`\` → `/` on Windows), leading drive slashes (`/C:/` → `C:/`), bare drive roots
    /// (`C:` → `C:/`), and trims non-root trailing slashes (`"/a/"` → `"/a"`, preserving `"/"` and `"C:/"`).
    static func normalizedPath(_ path: String) -> String {
        #if os(Windows)
        return normalizeWindowsPath(path)
        #else
        var p = path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
        #endif
    }

    /// Windows path normalization (exposed internally for cross-platform unit tests).
    static func normalizeWindowsPath(_ path: String) -> String {
        var p = path.replacingOccurrences(of: "\\", with: "/")
        // Strip leading "/" before Windows drive letters ("/C:/Users/..." or "/C:" from URL.path).
        if p.count >= 3, p.first == "/" {
            let i1 = p.index(after: p.startIndex)
            let i2 = p.index(after: i1)
            let drive = p[i1]
            if ((drive >= "A" && drive <= "Z") || (drive >= "a" && drive <= "z")), p[i2] == ":",
               p.count == 3 || p[p.index(after: i2)] == "/" {
                p.removeFirst()
            }
        }
        // Bare 2-char drive root ("C:") → "C:/" so `parent("C:/foo")` matches `normalizedPath("C:/")`.
        if p.count == 2 {
            let drive = p[p.startIndex]
            let second = p[p.index(after: p.startIndex)]
            if ((drive >= "A" && drive <= "Z") || (drive >= "a" && drive <= "z")), second == ":" {
                p.append("/")
            }
        }
        while p.count > 1 && p.hasSuffix("/") {
            if p.count == 3, p[p.index(p.startIndex, offsetBy: 1)] == ":" { break }
            p.removeLast()
        }
        return p
    }

    static func samePath(_ a: String, _ b: String) -> Bool {
        sameNormalizedPath(normalizedPath(a), normalizedPath(b))
    }

    private static func sameNormalizedPath(_ na: String, _ nb: String) -> Bool {
        #if os(Windows)
        return na.caseInsensitiveCompare(nb) == .orderedSame
        #else
        return na == nb
        #endif
    }

    private static func spellings(of path: String) -> [String] {
        let norm = normalizedPath(path)
        let real = normalizedPath(realPath(norm))
        return sameNormalizedPath(norm, real) ? [norm] : [norm, real]
    }

    public static func isInside(_ path: String, _ folder: String) -> Bool {
        isInsideNormalized(normalizedPath(path), normalizedPath(folder))
    }

    private static func isInsideNormalized(_ p: String, _ f: String) -> Bool {
        guard !f.isEmpty, !sameNormalizedPath(p, f) else { return false }
        let prefix = f.hasSuffix("/") ? f : f + "/"
        #if os(Windows)
        return p.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil
        #else
        return p.hasPrefix(prefix)
        #endif
    }

    public static func parent(_ path: String) -> String {
        normalizedPath((normalizedPath(path) as NSString).deletingLastPathComponent)
    }

    /// The path as a walk of the folder reports it (/private/var where `standardizedFileURL` says /var).
    /// On POSIX, falls back to resolving symlink targets step-by-step when `realpath` returns `nil` so dangling
    /// symlinks (such as an unplugged external drive) still retain their resolved target path for `prune` and `scope`.
    public static func realPath(_ path: String) -> String {
        #if os(Windows)
        let norm = normalizedPath(path)
        guard !norm.isEmpty else { return norm }
        return normalizedPath(URL(fileURLWithPath: norm).resolvingSymlinksInPath().path)
        #else
        if let real = realpath(path, nil) {
            defer { free(real) }
            return String(cString: real)
        }
        return resolveDanglingPath(path)
        #endif
    }

    #if !os(Windows)
    private static func readLinkTarget(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = readlink(path, &buffer, buffer.count - 1)
        if length > 0 {
            if length >= buffer.count - 1 {
                return try? FileManager.default.destinationOfSymbolicLink(atPath: path)
            }
            return String(decoding: buffer.prefix(length).map { UInt8(truncatingIfNeeded: $0) }, as: UTF8.self)
        }
        return nil
    }

    private static func resolveDanglingPath(_ path: String) -> String {
        guard !path.isEmpty else { return path }
        var isAbsolute = path.hasPrefix("/")
        var remaining = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var resolvedParts: [String] = []
        var hops = 0
        let maxHops = 40
        var followedLink = false
        var index = 0

        while index < remaining.count {
            let part = remaining[index]
            index += 1
            if part == "." { continue }
            if part == ".." {
                if !resolvedParts.isEmpty {
                    resolvedParts.removeLast()
                } else if !isAbsolute {
                    resolvedParts.append("..")
                }
                continue
            }
            resolvedParts.append(part)
            let candidate = (isAbsolute ? "/" : "") + resolvedParts.joined(separator: "/")
            if let target = readLinkTarget(candidate) {
                guard hops < maxHops else { return path }   // symlink cycle (ELOOP)
                hops += 1
                followedLink = true
                let targetParts = target.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                let tail = Array(remaining[index...])
                if target.hasPrefix("/") {
                    isAbsolute = true
                    resolvedParts = []
                } else {
                    resolvedParts.removeLast()
                }
                remaining = targetParts + tail
                index = 0
            }
        }

        guard followedLink else { return path }
        if isAbsolute {
            return resolvedParts.isEmpty ? "/" : "/" + resolvedParts.joined(separator: "/")
        }
        return resolvedParts.isEmpty ? "." : resolvedParts.joined(separator: "/")
    }
    #endif

    private static func unique(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.filter { path in
            let norm = normalizedPath(path)
            #if os(Windows)
            let key = norm.lowercased()
            #else
            let key = norm
            #endif
            return seen.insert(key).inserted
        }
    }
}
