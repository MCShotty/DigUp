import Foundation

/// A file the crawler decided to index.
public struct Candidate: Sendable {
    public let path: String
    public let kind: FileKind
    public let size: Int64
    public let mtime: Double
    public let inode: UInt64
    public let device: UInt64
}

public struct CrawlReport: Sendable {
    public var candidates: [Candidate] = []
    public var skipped: [String: Int] = [:]          // reason → files
    public var skippedFolders: [String: Int] = [:]   // reason → folders not walked into
    public var datasets: [String: Int] = [:]         // folder → files skipped as a dataset
    /// What each chosen folder left out, by reason (the same counts as `skipped`, split by folder), so the apps can
    /// say why a folder shows fewer files than it holds.
    public var leftOut: [String: [String: Int]] = [:]
    /// Roots or subfolders that failed to open/list during the crawl; `Indexer.sync` keeps existing rows under them.
    public var unreadableFolders: [String] = []
}

/// Entries checked during a folder walk, including files that may later be skipped.
/// The count is cumulative across roots and is not an indexing total.
public struct CrawlProgress: Sendable, Equatable {
    public let checked: Int
    public let root: String?

    public init(checked: Int, root: String?) {
        self.checked = checked
        self.root = root
    }
}

/// Walks the chosen folders and applies `Rules`. Reads metadata only, never file contents (except the 600-byte
/// sniff that tells a real MPEG-TS video from a TypeScript file).
///
/// For the code index (`IndexOptions.code`) it walks the code folders instead: code files only (`Rules.classifyCode`),
/// in a git repo only those git keeps (`GitFiles`), and none in vendored or built folders.
public enum Crawler {
    /// The folder can be opened for listing, as a walk of it would (a folder macOS won't let us read, or one that's
    /// gone, says no). Opening is enough: listing a cloud folder's top level could take a while.
    public static func canList(_ url: URL) -> Bool { FileSystem.canList(url.path) }

    /// Normalizes a path into a deduplication/lookup key (case-folded on Windows, exact on POSIX).
    static func pathKey(_ path: String) -> String {
        let norm = FolderSelection.normalizedPath(path)
        #if os(Windows)
        return norm.lowercased()
        #else
        return norm
        #endif
    }

    /// Windows path lookup key helper (exposed internally for cross-platform unit tests).
    static func windowsPathKey(_ path: String) -> String {
        FolderSelection.normalizeWindowsPath(path).lowercased()
    }

    public static func crawl(_ roots: [URL], options: IndexOptions,
                             progress: ((CrawlProgress) -> Void)? = nil) -> CrawlReport {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let realHome = home.isEmpty ? "" : FolderSelection.normalizedPath(FolderSelection.realPath(home))
        let keys = FileSystem.crawlKeys
        let keySet = Set(keys)
        var report = CrawlReport()
        var projectRoots = Set<String>()
        var repos = GitRepos()
        var found: [Candidate] = []
        var foundRoot: [String: String] = [:]   // pathKey → the chosen folder it was found under
        var seenFiles = Set<String>()           // pathKey of canonical file paths already visited across roots
        var seenSkippedDirs = Set<String>()     // pathKey of canonical skipped folder paths (avoid double-counting)
        final class UnreadableCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var paths = Set<String>()
            func add(_ path: String) { lock.withLock { _ = paths.insert(path) } }
            func all() -> [String] { lock.withLock { Array(paths).sorted() } }
        }
        let unreadable = UnreadableCollector()

        func leftOut(_ reason: String, under root: String) {
            report.skipped[reason, default: 0] += 1
            report.leftOut[root, default: [:]][reason, default: 0] += 1
        }

        let standardizedRoots = roots.map { $0.standardizedFileURL }
        var rootPaths = Set<String>()
        for root in standardizedRoots {
            let norm = FolderSelection.normalizedPath(root.path)
            let real = FolderSelection.normalizedPath(FolderSelection.realPath(norm))
            rootPaths.insert(pathKey(norm))
            rootPaths.insert(pathKey(real))
        }
        var checked = 0
        let clock = ContinuousClock()
        var lastUpdate = clock.now

        for root in standardizedRoots {
            progress?(CrawlProgress(checked: checked, root: root.path))
            lastUpdate = clock.now
            let normRoot = FolderSelection.normalizedPath(root.path)
            let real = FolderSelection.normalizedPath(FolderSelection.realPath(normRoot))
            guard Crawler.canList(root) else {
                unreadable.add(normRoot)
                unreadable.add(real)
                continue
            }
            if Rules.isCacheDirectory(root) {
                if seenSkippedDirs.insert(pathKey(real)).inserted {
                    report.skippedFolders["cache folder", default: 0] += 1
                }
                continue
            }
            // A folder chosen on purpose is read whole, whatever markers it holds (a home folder with its dotfiles in
            // git, a repo of notes and pictures); the code-project rule applies to project folders found inside it.
            if options.code { repos.enterRoot(path: normRoot, real: real) }
            // A skip applies inside the chosen folders that contain it: a folder chosen inside a skipped one is
            // walked whole (`FolderSelection`). The walk reports real paths (/private/var, where the root says /var).
            let skips = options.excludedFolders.filter { excluded in
                let realExcluded = FolderSelection.realPath(excluded)
                return FolderSelection.isInside(excluded, normRoot)
                    || FolderSelection.isInside(excluded, real)
                    || FolderSelection.isInside(realExcluded, normRoot)
                    || FolderSelection.isInside(realExcluded, real)
            }.flatMap { [$0, FolderSelection.realPath($0)] }

            let rootIsAlias = !FolderSelection.samePath(normRoot, real)
            let normPrefix = normRoot.hasSuffix("/") ? normRoot : normRoot + "/"
            let realPrefix = real.hasSuffix("/") ? real : real + "/"
            let canonical: @Sendable (String) -> String = { rawPath in
                let norm = FolderSelection.normalizedPath(rawPath)
                guard rootIsAlias else { return norm }
                if FolderSelection.samePath(norm, normRoot) { return real }
                #if os(Windows)
                if let range = norm.range(of: normPrefix, options: [.anchored, .caseInsensitive]) {
                    return realPrefix + norm[range.upperBound...]
                }
                #else
                if norm.hasPrefix(normPrefix) {
                    return realPrefix + norm.dropFirst(normPrefix.count)
                }
                #endif
                return norm
            }

            func hasProjectAncestor(_ folder: String) -> Bool {
                var current = folder
                while !FolderSelection.samePath(current, real), !FolderSelection.samePath(current, normRoot) {
                    if projectRoots.contains(pathKey(current)) { return true }
                    let parent = FolderSelection.normalizedPath((current as NSString).deletingLastPathComponent)
                    guard !FolderSelection.samePath(parent, current), !parent.isEmpty else { break }
                    current = parent
                }
                return false
            }

            #if os(Windows)
            guard let walker = FileSystem.walk(root) else {
                unreadable.add(normRoot)
                unreadable.add(real)
                continue
            }
            #else
            // Pass the resolved `real` URL: on Linux `swift-corelibs-foundation`'s `enumerator(at:)` uses `FTS_PHYSICAL`
            // and yields zero entries for a symlinked root URL; macOS already traverses `real`, keeping both consistent.
            guard let walker = fm.enumerator(at: URL(fileURLWithPath: real), includingPropertiesForKeys: keys,
                                             options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                             errorHandler: { url, _ in
                                                 let norm = FolderSelection.normalizedPath(url.path)
                                                 unreadable.add(norm)
                                                 unreadable.add(canonical(norm))
                                                 return true
                                             }) else {
                unreadable.add(normRoot)
                unreadable.add(real)
                continue
            }
            #endif

            func markProjectParent(of entryURL: URL) {
                let parent = FolderSelection.normalizedPath(entryURL.deletingLastPathComponent().path)
                guard !FolderSelection.samePath(parent, normRoot), !FolderSelection.samePath(parent, real) else { return }
                projectRoots.insert(pathKey(parent))
                projectRoots.insert(pathKey(canonical(parent)))
            }

            func visit(_ url: URL) {
                #if os(Windows)
                // Foundation's resource values can trap on 2–4 GiB files, even for isDirectory alone.
                // DirectoryWalk supplies this bit from WIN32_FIND_DATAW without asking Foundation.
                let values: URLResourceValues? = nil
                let isDirectory = url.hasDirectoryPath
                #elseif canImport(UniformTypeIdentifiers)
                let values = try? url.resourceValues(forKeys: keySet)
                let isDirectory = values?.isDirectory == true
                #else
                // On Linux, neither `FileSystem.isPackage` nor `Rules.classify` reads `URLResourceValues`, and
                // `FileManager.enumerator` already sets `url.hasDirectoryPath` from `fts_read`.
                let values: URLResourceValues? = nil
                let isDirectory = url.hasDirectoryPath
                #endif
                let isPackage = FileSystem.isPackage(url, values)
                let canonPath = canonical(url.path)
                let canonKey = pathKey(canonPath)
                if isDirectory, !isPackage {
                    let folderSkip: String?
                    var gitProbe: Rules.GitDirProbe = .none
                    if let reason = Rules.skipReason(forFolder: url, home: home, realHome: realHome, excluded: skips) {
                        folderSkip = reason
                    } else if options.code {
                        if Rules.codeSkippedFolderNames.contains(url.lastPathComponent) {
                            folderSkip = "vendored or built code"
                        } else {
                            gitProbe = Rules.probeGitEntry(in: url.path)
                            if gitProbe == .file {
                                folderSkip = "submodule or worktree"
                            } else if repos.ignoresDirectory(canonPath) {
                                folderSkip = "ignored by git"
                            } else {
                                folderSkip = nil
                            }
                        }
                    } else {
                        folderSkip = nil
                    }
                    if let reason = folderSkip {
                        walker.skipDescendants()
                        if seenSkippedDirs.insert(canonKey).inserted {
                            report.skippedFolders[reason, default: 0] += 1
                            report.leftOut[root.path, default: [:]]["folders " + reason, default: 0] += 1
                        }
                    } else {
                        #if os(Windows)
                        if !FileSystem.canList(url.path) {
                            walker.skipDescendants()
                            unreadable.add(FolderSelection.normalizedPath(url.path))
                            unreadable.add(canonPath)
                            return
                        }
                        #endif
                        if options.code {
                            if gitProbe == .directory {
                                repos.enter(url.path, canonical: canonPath, hasGitDirectory: true)
                            }
                        } else if !hasProjectAncestor(canonPath) {
                            let dir = FolderSelection.normalizedPath(url.path)
                            let dotGit = dir.hasSuffix("/") ? dir + ".git" : dir + "/.git"
                            if FileSystem.info(of: dotGit) != nil {
                                // Visible project markers (`package.json`, `Cargo.toml`, `*.xcodeproj`, …) are caught from
                                // the walker stream as their entries arrive; `.git` is hidden, so one `lstat` checks it.
                                projectRoots.insert(pathKey(dir))
                                projectRoots.insert(canonKey)
                            }
                        }
                    }
                    return
                }
                if isPackage {
                    walker.skipDescendants()   // macOS's enumerator never enters one; elsewhere it would
                    if !options.code, Rules.projectBundleExtensions.contains(url.pathExtension.lowercased()) {
                        markProjectParent(of: url)
                    }
                    guard seenFiles.insert(canonKey).inserted else { return }
                    let library = ["photoslibrary", "photolibrary"].contains(url.pathExtension.lowercased())
                    leftOut(library ? "Photos library" : "app or bundle", under: root.path)
                    return
                }
                if !options.code, Rules.visibleProjectMarkers.contains(url.lastPathComponent) {
                    markProjectParent(of: url)
                }
                guard seenFiles.insert(canonKey).inserted else { return }
                var cachedInfo: FileInfo?
                #if os(Windows)
                cachedInfo = walker.currentInfo
                #endif
                let classification: Classification
                if options.code {
                    let ext = url.pathExtension.lowercased()
                    if (ext == "ts" || ext == "mts"), cachedInfo == nil {
                        cachedInfo = FileSystem.info(of: url.path)
                    }
                    classification = Rules.classifyCode(url, options: options, info: cachedInfo)
                } else {
                    classification = Rules.classify(url, values: values, options: options)
                }
                switch classification {
                case .ignore:
                    leftOut("other type", under: root.path)
                case .skip(let reason):
                    leftOut(reason, under: root.path)
                case .index(let kind):
                    guard let info = cachedInfo ?? FileSystem.info(of: url.path), info.isRegular else {
                        leftOut("link or special file", under: root.path)
                        return
                    }
                    // Reading a dataless placeholder (iCloud "Optimize Mac Storage", File Providers) downloads it.
                    if info.dataless {
                        leftOut("in the cloud, not downloaded", under: root.path)
                        return
                    }
                    if options.code {
                        // Too big to be written by hand; a notebook's file holds its outputs too.
                        let limit = url.pathExtension.lowercased() == "ipynb" ? options.maxNotebookBytes
                            : options.maxCodeBytes
                        if info.size > limit {
                            leftOut("too big to be written by hand", under: root.path)
                            return
                        }
                        if repos.ignores(url.path) {
                            leftOut("ignored by git", under: root.path)
                            return
                        }
                    }
                    foundRoot[pathKey(url.path)] = root.path
                    found.append(Candidate(path: url.path, kind: kind, size: info.size, mtime: info.mtime,
                                           inode: info.inode, device: info.device))
                }
            }

            // URL resource values are autoreleased; draining per file keeps a big walk from piling them up (the app
            // crawls on a background queue whose pool only drains when the whole sync is done).
            while let url = autoreleasepool(invoking: { walker.nextObject() as? URL }) {
                if let progress {
                    checked += 1
                    let now = clock.now
                    if now - lastUpdate >= .milliseconds(250) {
                        progress(CrawlProgress(checked: checked, root: root.path))
                        lastUpdate = now
                    }
                }
                autoreleasepool {
                    visit(url)
                }
            }
        }

        // Inside a code project only screenshots count (assets, fixtures and datasets don't). Stop climbing at any
        // explicitly chosen root so a chosen project (or subfolder of it) is read whole even when its parent is chosen.
        var inProject: [String: Bool] = [:]
        func isInProject(_ folder: String) -> Bool {
            let norm = FolderSelection.normalizedPath(folder)
            let key = pathKey(norm)
            if let known = inProject[key] { return known }
            if rootPaths.contains(key) {
                inProject[key] = false
                return false
            }
            if projectRoots.contains(key) {
                inProject[key] = true
                return true
            }
            let parent = FolderSelection.normalizedPath((norm as NSString).deletingLastPathComponent)
            let answer = !FolderSelection.samePath(parent, norm) && !parent.isEmpty && isInProject(parent)
            inProject[key] = answer
            return answer
        }
        var kept: [Candidate] = []
        for file in found {
            if !options.code, file.kind != .screenshot, isInProject((file.path as NSString).deletingLastPathComponent) {
                leftOut("inside a code project", under: foundRoot[pathKey(file.path)] ?? "")
            } else {
                kept.append(file)
            }
        }

        if !options.includeDatasets, !options.code {
            let result = Rules.datasetFolderKinds(kept.map {
                (FolderSelection.normalizedPath(($0.path as NSString).deletingLastPathComponent),
                 (($0.path as NSString).lastPathComponent as NSString).deletingPathExtension, $0.kind)
            }, roots: rootPaths)
            if !result.counts.isEmpty {
                report.datasets = result.counts
                kept.removeAll { file in
                    let dir = FolderSelection.normalizedPath((file.path as NSString).deletingLastPathComponent)
                    let skip = result.folderKinds[dir]?.contains(file.kind) == true
                    if skip { leftOut("dataset", under: foundRoot[pathKey(file.path)] ?? "") }
                    return skip
                }
            }
        }
        report.candidates = kept
        report.unreadableFolders = unreadable.all()
        progress?(CrawlProgress(checked: checked, root: nil))
        return report
    }
}

/// The git repos a code crawl walks through, and the files each keeps (`GitFiles`): a file git ignores (a build, an
/// environment, data, a secret listed in .gitignore) isn't code search's to read. A folder that isn't in a repo, or a
/// Mac without git, has no list: everything there counts.
struct GitRepos {
    /// Repo folder key → the files git keeps in it (paths relative to it), or nil when git couldn't say.
    private var files: [String: Set<String>?] = [:]
    /// Repo folder key → ancestor directories containing at least one kept file or unignored nested repo (for subtree pruning).
    private var keptDirs: [String: Set<String>?] = [:]
    /// Folder key → the repo it's in (nil: none), as the walk found them.
    private var repoOf: [String: String?] = [:]
    /// Symlinked chosen root → canonical real path, so paths walked through a symlink resolve against the repo root.
    private var rootAliases: [(from: String, to: String)] = []

    private mutating func registerRepo(_ folder: String) {
        let key = Crawler.pathKey(folder)
        guard files[key] == nil else { return }
        let kept = Self.normalizeKept(GitFiles.list(folder))
        files[key] = kept
        keptDirs[key] = Self.buildKeptDirs(kept)
    }

    /// A chosen folder: a repo itself, or inside one (a repo's subfolder chosen on its own).
    mutating func enterRoot(path: String, real: String? = nil) {
        let normPath = FolderSelection.normalizedPath(path)
        let normReal = FolderSelection.normalizedPath(real ?? FolderSelection.realPath(normPath))
        if !FolderSelection.samePath(normPath, normReal) {
            rootAliases.append((from: normPath, to: normReal))
            rootAliases.sort { $0.from.count > $1.from.count }
        }
        var folder = normReal
        while true {
            let gitEntry = folder.hasSuffix("/") ? folder + ".git" : folder + "/.git"
            if FileManager.default.fileExists(atPath: gitEntry) {
                registerRepo(folder)
                repoOf[Crawler.pathKey(normReal)] = folder
                repoOf[Crawler.pathKey(normPath)] = folder
                return
            }
            let parent = FolderSelection.normalizedPath((folder as NSString).deletingLastPathComponent)
            guard !FolderSelection.samePath(parent, folder), !parent.isEmpty else { break }
            folder = parent
        }
        repoOf[Crawler.pathKey(normReal)] = .some(nil)
        repoOf[Crawler.pathKey(normPath)] = .some(nil)
    }

    /// A folder the walk goes into: a repo of its own when it has a .git folder (a submodule's or a worktree's .git
    /// file keeps it out of the walk: `Rules.codeSkipReason`).
    mutating func enter(_ path: String, canonical: String? = nil, hasGitDirectory: Bool? = nil) {
        let norm = FolderSelection.normalizedPath(path)
        let canon = FolderSelection.normalizedPath(canonical ?? norm)
        let isRepo: Bool
        if let hasGitDirectory {
            isRepo = hasGitDirectory
        } else {
            var isFolder: ObjCBool = false
            let gitEntry = norm.hasSuffix("/") ? norm + ".git" : norm + "/.git"
            isRepo = FileManager.default.fileExists(atPath: gitEntry, isDirectory: &isFolder) && isFolder.boolValue
        }
        if isRepo {
            registerRepo(canon)
            repoOf[Crawler.pathKey(canon)] = canon
            repoOf[Crawler.pathKey(norm)] = canon
        }
    }

    private static func normalizeKept(_ list: Set<String>?) -> Set<String>? {
        guard let list else { return nil }
        #if os(Windows)
        return Set(list.map { $0.lowercased() })
        #else
        return list
        #endif
    }

    /// Builds the set of relative directories inside a repo that hold at least one kept file (or unignored nested repo,
    /// which `git ls-files` emits with a trailing `/`) so the crawler can prune entire gitignored subtrees at once.
    private static func buildKeptDirs(_ kept: Set<String>?) -> Set<String>? {
        guard let kept else { return nil }
        var dirs = Set<String>()
        for entry in kept {
            var slice = entry[...]
            if slice.hasSuffix("/") {
                slice = slice.dropLast()
                if !slice.isEmpty { dirs.insert(String(slice)) }
            }
            while let slash = slice.lastIndex(of: "/") {
                slice = slice[..<slash]
                if slice.isEmpty { break }
                if !dirs.insert(String(slice)).inserted { break }
            }
        }
        return dirs
    }

    private func resolveAlias(_ path: String) -> String {
        let norm = FolderSelection.normalizedPath(path)
        for alias in rootAliases {
            if FolderSelection.samePath(norm, alias.from) { return alias.to }
            let prefix = alias.from.hasSuffix("/") ? alias.from : alias.from + "/"
            let replacement = alias.to.hasSuffix("/") ? alias.to : alias.to + "/"
            #if os(Windows)
            if let range = norm.range(of: prefix, options: [.anchored, .caseInsensitive]) {
                return replacement + norm[range.upperBound...]
            }
            #else
            if norm.hasPrefix(prefix) {
                return replacement + norm.dropFirst(prefix.count)
            }
            #endif
        }
        return norm
    }

    /// The repo `folder` is in, from the closest folder the walk has seen.
    private mutating func repo(of folder: String) -> String? {
        let norm = FolderSelection.normalizedPath(folder)
        let key = Crawler.pathKey(norm)
        if let known = repoOf[key] { return known }
        let parent = FolderSelection.normalizedPath((norm as NSString).deletingLastPathComponent)
        let answer = !FolderSelection.samePath(parent, norm) && !parent.isEmpty ? repo(of: parent) : nil
        repoOf[key] = answer
        return answer
    }

    /// Whether an entire directory subtree inside a known git repo contains zero kept files and can be skipped whole.
    mutating func ignoresDirectory(_ path: String) -> Bool {
        let resolved = resolveAlias(path)
        let parent = FolderSelection.normalizedPath((resolved as NSString).deletingLastPathComponent)
        guard let repo = repo(of: parent), let dirs = keptDirs[Crawler.pathKey(repo)] ?? nil else { return false }
        if FolderSelection.samePath(resolved, repo) { return false }
        let drop = repo.hasSuffix("/") ? repo.count : repo.count + 1
        guard resolved.count >= drop else { return false }
        let relative = String(resolved.dropFirst(drop))
        #if os(Windows)
        return !dirs.contains(relative.lowercased())
        #else
        return !dirs.contains(relative)
        #endif
    }

    /// Whether git ignores the file at `path` (in a repo whose files git listed).
    mutating func ignores(_ path: String) -> Bool {
        let resolved = resolveAlias(path)
        guard let repo = repo(of: (resolved as NSString).deletingLastPathComponent),
              let kept = files[Crawler.pathKey(repo)] ?? nil
        else { return false }
        let drop = repo.hasSuffix("/") ? repo.count : repo.count + 1
        guard resolved.count >= drop else { return false }
        let relative = String(resolved.dropFirst(drop))
        #if os(Windows)
        return !kept.contains(relative.lowercased())
        #else
        return !kept.contains(relative)
        #endif
    }
}

/// The files git keeps in a repo: tracked ones, and new ones its .gitignore doesn't leave out.
enum GitFiles {
    /// Safety cap for `git ls-files -z` stdout (64 MiB ≈ ~1 million paths) to prevent unbounded memory growth.
    static let maxOutputBytes = 64 << 20

    /// Arguments passed to `git` to list tracked + unignored files without executing repo hooks/monitors or failing
    /// on cross-UID/external-drive ownership checks (`safe.directory=*`).
    static func arguments(for repo: String, nullDevice: String) -> [String] {
        ["-c", "safe.directory=*", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=\(nullDevice)", "-C", repo,
         "ls-files", "-z", "--cached", "--others", "--exclude-standard"]
    }

    /// Paths relative to `repo`, or nil when git can't say (no git, not a repo, an error). The git is `FileSystem.git`.
    static func list(_ repo: String) -> Set<String>? {
        guard let git = FileSystem.git else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        // A repo that arrived unzipped or copied keeps its own .git/config, which can name a program (core.fsmonitor
        // runs for ls-files; hooks could for anything else): those settings are overridden, and the system's and
        // the user's config files are left out, so no config git reads here can run anything.
        #if os(Windows)
        let nullDevice = "NUL"
        #else
        let nullDevice = "/dev/null"
        #endif
        process.arguments = arguments(for: repo, nullDevice: nullDevice)
        // Reading only: never wait for, or take, the repo's lock (an editor's git may be busy in it).
        #if os(Windows)
        let hostEnv = ProcessInfo.processInfo.environment
        var env: [String: String] = [
            "GIT_OPTIONAL_LOCKS": "0",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": nullDevice,
        ]
        for key in ["SystemRoot", "WINDIR", "SYSTEMDRIVE", "TEMP", "TMP", "USERPROFILE", "HOMEDRIVE", "HOMEPATH", "PATHEXT"] {
            if let match = hostEnv.first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame }) {
                env[match.key] = match.value
            }
        }
        let gitDir = (git as NSString).deletingLastPathComponent
        let existingPath = hostEnv.first(where: { $0.key.caseInsensitiveCompare("PATH") == .orderedSame })?.value
        env["Path"] = existingPath.map { "\(gitDir);\($0)" } ?? gitDir
        process.environment = env
        #else
        process.environment = ["GIT_OPTIONAL_LOCKS": "0", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": nullDevice,
                               "PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()]
        #endif
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let reader = output.fileHandleForReading
        let data = IntelNPU.readAllData(from: reader, limit: maxOutputBytes + 1)
        try? reader.close()
        process.waitUntilExit()
        guard process.terminationStatus == 0, data.count <= maxOutputBytes else { return nil }
        return Set(data.split(separator: 0).compactMap { String(data: Data($0), encoding: .utf8) })
    }
}
