import Foundation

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
                pathForms.contains { p in samePath(p, f) || reaches(p, from: f, home: home, isFile: isFile) }
            }
            guard reached else { return false }
            return !skipForms.contains { sForms in
                let skipInsideFolder = folderForms.contains { f in
                    sForms.contains { s in isInside(s, f) }
                }
                guard skipInsideFolder else { return false }
                return sForms.contains { s in
                    pathForms.contains { p in samePath(p, s) || isInside(p, s) }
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
        guard isInside(path, folder) else { return false }
        let normPath = normalizedPath(path)
        let normFolder = normalizedPath(folder)
        let drop = normFolder.hasSuffix("/") ? normFolder.count : normFolder.count + 1
        let rest = normPath.dropFirst(drop)
        let parts = rest.split(separator: "/")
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
        #endif
        var current = normFolder
        for (index, part) in parts.enumerated() {
            let name = String(part)
            if name.hasPrefix(".") { return false }
            let isFileBasename = lastIsFile && index == parts.count - 1
            if !isFileBasename {
                if name.hasSuffix(".noindex") || Rules.skippedFolderNames.contains(name) { return false }
                current = current == "/" ? "/" + name : (current.hasSuffix("/") ? current + name : current + "/" + name)
                #if os(macOS)
                if !library.isEmpty, samePath(current, library) || samePath(current, realLibrary) {
                    return false
                }
                #endif
            }
        }
        return true
    }

    /// The closest chosen (or kept) folder that searches `path`.
    public func searchedAs(_ path: String) -> String? {
        (kept + chosen).filter { folder in
            (Self.samePath(path, folder) || Self.isInside(path, folder))
                && Self.isSearched(path, folders: [folder], skipped: skipped)
        }.max { $0.count < $1.count }
    }

    /// What the indexer gets: kept and chosen folders, without those another one already searches whole.
    public var folders: [String] {
        let all = Self.unique(kept + chosen)
        return all.filter { folder in
            !all.contains { other in
                !Self.samePath(other, folder) && Self.isInside(folder, other)
                    && Self.isSearched(folder, folders: [other], skipped: skipped, isFile: false)
            }
        }
    }

    /// The skips that leave something out (inside a folder that's searched).
    public var effectiveSkips: [String] {
        let folders = self.folders
        return skipped.filter { skip in folders.contains { Self.isInside(skip, $0) } }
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

    /// Normalizes separators (`\` → `/` on Windows) and trims non-root trailing slashes (`"/a/"` → `"/a"`, preserving
    /// `"/"` and Windows drive roots like `"C:/"`).
    static func normalizedPath(_ path: String) -> String {
        #if os(Windows)
        var p = path.replacingOccurrences(of: "\\", with: "/")
        while p.count > 1 && p.hasSuffix("/") {
            if p.count == 3, p[p.index(p.startIndex, offsetBy: 1)] == ":" { break }
            p.removeLast()
        }
        return p
        #else
        var p = path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
        #endif
    }

    static func samePath(_ a: String, _ b: String) -> Bool {
        let na = normalizedPath(a), nb = normalizedPath(b)
        #if os(Windows)
        return na.caseInsensitiveCompare(nb) == .orderedSame
        #else
        return na == nb
        #endif
    }

    private static func spellings(of path: String) -> [String] {
        let norm = normalizedPath(path)
        let real = normalizedPath(realPath(norm))
        return samePath(norm, real) ? [norm] : [norm, real]
    }

    public static func isInside(_ path: String, _ folder: String) -> Bool {
        let p = normalizedPath(path)
        let f = normalizedPath(folder)
        guard !f.isEmpty, !samePath(p, f) else { return false }
        let prefix = f.hasSuffix("/") ? f : f + "/"
        #if os(Windows)
        return p.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil
        #else
        return p.hasPrefix(prefix)
        #endif
    }

    public static func parent(_ path: String) -> String {
        (normalizedPath(path) as NSString).deletingLastPathComponent
    }

    /// The path as a walk of the folder reports it (/private/var where `standardizedFileURL` says /var).
    public static func realPath(_ path: String) -> String {
        #if os(Windows)
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        #else
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
        #endif
    }

    private static func unique(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }
}
