import Foundation

public enum Classification: Equatable, Sendable {
    case index(FileKind)
    case skip(String)   // a reason worth reporting ("code or data file")
    case ignore         // a type we don't handle at all
}

/// What gets indexed. The defaults come from a real developer's Mac: Spotlight types 57k TypeScript files as movies,
/// one repo holds a 55k-clip dataset, and screenshot tools move screenshots into code projects.
public enum Rules {
    /// Folders never worth walking into. Hidden folders and bundles are skipped by the enumerator itself.
    static let skippedFolderNames: Set<String> = [
        "node_modules", "bower_components", "venv", "site-packages", "__pycache__", "DerivedData", "Pods", "Carthage",
    ]

    /// Any of these in a folder makes it a code project, where only screenshots are indexed.
    static let projectMarkers = [
        ".git", "package.json", "Package.swift", "pyproject.toml", "setup.py", "requirements.txt", "Cargo.toml",
        "go.mod", "pom.xml", "build.gradle", "build.gradle.kts", "Gemfile", "composer.json", "CMakeLists.txt",
    ]
    /// Visible project markers (detected directly during crawling without re-listing directories).
    static let visibleProjectMarkers: Set<String> = Set(projectMarkers.filter { !$0.hasPrefix(".") })
    static let projectBundleExtensions: Set<String> = ["xcodeproj", "xcworkspace"]

    static let docExtensions: Set<String> = [
        "txt", "text", "md", "markdown", "typ", "rtf", "docx", "doc", "odt", "html", "htm", "xlsx", "pptx", "ods", "odp",
        "epub",
    ]

    /// FairPlay-protected music (Apple Music downloads, iTunes Store songs bought before 2009): only the Music app can
    /// play it. Reading it fails ("Cannot Decode", "may be damaged"), so it's skipped rather than counted as failed.
    static let protectedExtensions: Set<String> = ["m4p"]

    /// Source code and data files: off by default (your editor and ripgrep search them better, and they flood an index).
    static let codeExtensions: Set<String> = [
        "py", "ipynb", "c", "h", "cc", "cpp", "cxx", "hpp", "hh", "m", "mm", "swift", "tsx", "cts", "js", "jsx", "mjs",
        "cjs", "go", "rs", "java", "kt", "kts", "scala", "rb", "php", "cs", "fs", "sh", "bash", "zsh", "fish", "ps1",
        "lua", "pl", "r", "jl", "dart", "sql", "vue", "svelte", "css", "scss", "sass", "less", "json", "jsonl", "yaml",
        "yml", "toml", "xml", "plist", "gradle", "cmake", "mk", "lock", "log", "csv", "tsv", "ini", "cfg", "conf",
        "proto", "graphql", "tf", "nix", "zig", "hs", "ex", "exs", "erl", "clj", "elm", "ml", "vim", "el", "asm",
        "metal", "glsl", "hlsl", "wgsl", "cu", "pyi", "pyc",
    ]

    static let screenshotPrefixes = ["Screenshot", "Screen Shot", "CleanShot", "SCR-"]

    // MARK: Code (the code index, `IndexOptions.code`)

    /// Source files code search reads.
    static let sourceExtensions: Set<String> = [
        "py", "pyi", "pyx", "c", "h", "cc", "cpp", "cxx", "hpp", "hh", "hxx", "m", "mm", "swift", "ts", "tsx", "mts",
        "cts", "js", "jsx", "mjs", "cjs", "go", "rs", "java", "kt", "kts", "scala", "groovy", "rb", "php", "cs", "fs",
        "sh", "bash", "zsh", "fish", "ps1", "lua", "pl", "pm", "r", "jl", "dart", "sql", "vue", "svelte", "astro",
        "html", "htm", "css", "scss", "sass", "less", "gradle", "cmake", "mk", "proto", "graphql", "gql", "tf", "hcl",
        "nix", "zig", "hs", "ex", "exs", "erl", "clj", "cljs", "elm", "ml", "mli", "vim", "el", "lisp", "asm", "s",
        "metal", "glsl", "hlsl", "wgsl", "cu", "cuh", "ino", "v", "sv", "tex",
    ]
    /// What goes with code: a repo's docs and its settings.
    static let codeTextExtensions: Set<String> = [
        "md", "markdown", "rst", "adoc", "org", "typ", "txt", "yaml", "yml", "toml",
    ]
    /// Code known by its name alone.
    static let codeFileNames: Set<String> = [
        "Makefile", "makefile", "GNUmakefile", "Dockerfile", "Containerfile", "Justfile", "justfile", "Rakefile",
        "Gemfile", "Podfile", "Brewfile", "Procfile", "Vagrantfile", "Jenkinsfile",
    ]
    /// Folders code search doesn't go into, besides what git ignores: other people's code kept in a repo (vendor/,
    /// third_party/), what builds and runs leave (build/, dist/, a wandb run's copy of the code), for repos whose
    /// .gitignore doesn't list them and folders that aren't in git at all.
    public static let codeSkippedFolderNames: Set<String> = [
        "vendor", "Vendor", "vendored", "third_party", "third-party", "thirdparty", "3rdparty", "external", "extern",
        "deps", "build", "Build", "dist", "out", "target", "obj", "coverage", "htmlcov", "generated", "__generated__",
        "wandb", "mlruns", "lightning_logs",
    ]

    /// What code search reads in the code folders: source files, a repo's docs and settings, and notebooks. Never data
    /// (json, csv, lockfiles, logs), minified bundles, licenses, or anything that looks like a key or a password file.
    public static func classifyCode(_ url: URL, options: IndexOptions) -> Classification {
        classifyCode(url, options: options, info: nil)
    }

    static func classifyCode(_ url: URL, options: IndexOptions, info preloadedInfo: FileInfo?) -> Classification {
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        if options.excludedExtensions.contains(ext) { return .skip("excluded type") }
        if isSecret(name) { return .skip("key or password file") }
        let lower = name.lowercased()
        if lower.hasSuffix(".min.js") || lower.hasSuffix(".min.mjs") || lower.hasSuffix(".min.css") {
            return .skip("minified")
        }
        if ["license", "licence", "copying", "notice"].contains(where: lower.hasPrefix) { return .skip("license") }
        if ext == "ts" || ext == "mts" {
            let fileInfo = preloadedInfo ?? FileSystem.info(of: url.path)
            if fileInfo?.dataless == true { return .skip("in the cloud, not downloaded") }
            if isMPEGTransportStream(url, info: fileInfo) { return .ignore }   // a video
        }
        if sourceExtensions.contains(ext) || codeTextExtensions.contains(ext) || ext == "ipynb"
            || codeFileNames.contains(name) || name.hasPrefix("Dockerfile") {
            return .index(.code)
        }
        if codeExtensions.contains(ext) { return .skip("data file") }   // json, csv, lockfiles, logs, plists
        return .ignore
    }

    /// Keys, certificates, password and credential files: never read, wherever they are.
    static func isSecret(_ name: String) -> Bool {
        let lower = name.lowercased()
        let secretTypes: Set<String> = ["pem", "key", "p12", "pfx", "keystore", "jks", "ppk", "kdbx", "gpg", "asc",
                                        "crt", "cer", "der", "p8", "mobileprovision"]
        if secretTypes.contains((lower as NSString).pathExtension) { return true }
        return ["id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", ".env", "secret", "credential", ".netrc", ".npmrc",
                ".pypirc", "htpasswd", ".htpasswd", "password", "passwd"].contains(where: lower.hasPrefix)
    }

    enum GitDirProbe {
        case none, directory, file
    }

    /// Probes `<folder>/.git` once so `Crawler` can distinguish a git repo directory from a submodule/worktree file
    /// without stating `.git` twice per folder.
    static func probeGitEntry(in folderPath: String) -> GitDirProbe {
        let norm = FolderSelection.normalizedPath(folderPath)
        let dotGit = norm.hasSuffix("/") ? norm + ".git" : norm + "/.git"
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isFolder) else { return .none }
        return isFolder.boolValue ? .directory : .file
    }

    /// Why code search doesn't go into a folder (`codeSkippedFolderNames`), or nil.
    static func codeSkipReason(forFolder url: URL) -> String? {
        codeSkipReason(forFolder: url, gitEntry: nil)
    }

    static func codeSkipReason(forFolder url: URL, gitEntry: GitDirProbe?) -> String? {
        if codeSkippedFolderNames.contains(url.lastPathComponent) { return "vendored or built code" }
        // A submodule or a worktree (".git" is a file there): someone else's code, or a copy of a repo's own.
        let probe = gitEntry ?? probeGitEntry(in: url.path)
        if probe == .file { return "submodule or worktree" }
        return nil
    }

    /// MPEG-TS packets start with 0x47 every 188 bytes (or every 192 with a 4-byte timecode, as in .m2ts / AVCHD .mts).
    static func isMPEGTransportStream(_ url: URL) -> Bool {
        isMPEGTransportStream(url, info: nil)
    }

    static func isMPEGTransportStream(_ url: URL, info preloadedInfo: FileInfo?) -> Bool {
        guard let info = preloadedInfo ?? FileSystem.info(of: url.path),
              info.isRegular, !info.dataless, info.size >= 400 else { return false }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 600), data.count >= 400 else { return false }
        let bytes = [UInt8](data)
        return (bytes[0] == 0x47 && bytes[188] == 0x47 && bytes[376] == 0x47)
            || (bytes[4] == 0x47 && bytes[196] == 0x47 && bytes[388] == 0x47)
    }

    /// macOS marks screenshots with an extended attribute that survives moves and copies (`hasScreenshotMarker`); names
    /// are the fallback, and all there is elsewhere.
    public static func isScreenshot(_ url: URL) -> Bool {
        if hasScreenshotMarker(url) { return true }
        let name = url.lastPathComponent
        if screenshotPrefixes.contains(where: { name.hasPrefix($0) }) { return true }
        // GNOME, KDE's Spectacle and Windows save into a "Screenshots" folder, and so do most tools whose names say
        // nothing ("2026-02-10_10-10.png"); a picture there is a screenshot whatever it's called.
        return url.deletingLastPathComponent().lastPathComponent.caseInsensitiveCompare("Screenshots") == .orderedSame
    }

    /// Whether a change the folder watcher reports at `path` is where the crawl of `root` goes: not inside a folder it
    /// skips (hidden, .noindex and developer folders, ~/Library on macOS, the skipped ones). A change anywhere else
    /// asks for a sync that finds nothing new. With the home folder chosen, that's DigUp's own writes too: its index
    /// and its log live under ~/Library, and the log line about a change is a change again.
    public static func isWalked(_ path: String, root: String, home: String, excluded: [String]) -> Bool {
        let normPath = FolderSelection.normalizedPath(path)
        let normRoot = FolderSelection.normalizedPath(root)
        guard FolderSelection.samePath(normPath, normRoot) || FolderSelection.isInside(normPath, normRoot) else {
            return false
        }
        if isCacheDirectory(URL(fileURLWithPath: normRoot)) { return false }
        if FolderSelection.samePath(normPath, normRoot) { return true }
        // A skip applies only inside chosen folders that strictly contain it, matching `Crawler` and `FolderSelection`:
        // an explicitly chosen subfolder inside a skipped folder is walked whole.
        let realRoot = FolderSelection.normalizedPath(FolderSelection.realPath(normRoot))
        let activeExcluded = excluded.filter { ex in
            let realEx = FolderSelection.normalizedPath(FolderSelection.realPath(ex))
            return FolderSelection.isInside(ex, normRoot)
                || FolderSelection.isInside(ex, realRoot)
                || FolderSelection.isInside(realEx, normRoot)
                || FolderSelection.isInside(realEx, realRoot)
        }
        let realHome = home.isEmpty ? "" : FolderSelection.normalizedPath(FolderSelection.realPath(home))
        let drop = normRoot.hasSuffix("/") ? normRoot.count : normRoot.count + 1
        let parts = normPath.dropFirst(drop).split(separator: "/")
        guard !parts.isEmpty else { return true }
        var folder = normRoot
        for part in parts.dropLast() {
            folder = folder == "/" ? "/" + part : (folder.hasSuffix("/") ? folder + part : folder + "/" + part)
            if part.hasPrefix(".")
                || skipReason(forFolder: URL(fileURLWithPath: folder), home: home, realHome: realHome,
                              excluded: activeExcluded) != nil {
                return false
            }
        }
        let last = parts.last!
        if last.hasPrefix(".") { return false }
        if activeExcluded.contains(where: { FolderSelection.samePath(normPath, $0) || FolderSelection.isInside(normPath, $0) }) {
            return false
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: normPath, isDirectory: &isDir), isDir.boolValue {
            if skipReason(forFolder: URL(fileURLWithPath: normPath), home: home, realHome: realHome,
                          excluded: activeExcluded) != nil {
                return false
            }
        }
        return true
    }

    static func skipReason(forFolder url: URL, home: String, realHome: String? = nil, excluded: [String]) -> String? {
        let name = url.lastPathComponent
        if skippedFolderNames.contains(name) { return "developer folder" }
        if name.hasSuffix(".noindex") { return ".noindex folder" }
        if isCacheDirectory(url) { return "cache folder" }
        let folderPath = FolderSelection.normalizedPath(url.path)
        #if os(macOS)
        if !home.isEmpty {
            let normHome = FolderSelection.normalizedPath(home)
            let resolvedHome = realHome ?? FolderSelection.normalizedPath(FolderSelection.realPath(normHome))
            if FolderSelection.samePath(folderPath, normHome + "/Library")
                || (!resolvedHome.isEmpty && FolderSelection.samePath(folderPath, resolvedHome + "/Library")) {
                return "~/Library"
            }
        }
        #endif
        if excluded.contains(where: { FolderSelection.samePath(folderPath, $0) || FolderSelection.isInside(folderPath, $0) }) {
            return "excluded folder"
        }
        return nil
    }

    /// The Cache Directory Tagging specification requires this exact 43-byte header, not just the filename.
    static func isCacheDirectory(_ url: URL) -> Bool {
        let tag = url.appendingPathComponent("CACHEDIR.TAG")
        guard let info = FileSystem.info(of: tag.path), info.isRegular, !info.dataless,
              let handle = try? FileHandle(forReadingFrom: tag) else { return false }
        defer { try? handle.close() }
        let signature = Data("Signature: 8a477f597d28d172789f06886806bc55".utf8)
        return (try? handle.read(upToCount: signature.count)) == signature
    }

    static func isProjectRoot(_ folder: String) -> Bool {
        let base = FolderSelection.normalizedPath(folder)
        let prefix = base.hasSuffix("/") ? base : base + "/"
        if projectMarkers.contains(where: { FileSystem.info(of: prefix + $0) != nil }) { return true }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return false }
        return names.contains { projectBundleExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
    }

    static let cameraPrefixes = ["img", "dsc", "pxl", "mvimg", "vid", "gopr", "dji", "photo", "whatsapp", "screenshot"]
    private static let cameraPrefixBytes: [[UInt8]] = cameraPrefixes.map { Array($0.utf8) }

    /// Machine-made names like "clip_000123", "frame-0042" or "3f9a1c0e-…", but not camera names like "IMG_1234" or
    /// the date and time phones write ("20261021_143022", "2026-10-21 14.30.22").
    public static func looksMachineNamed(_ stem: String) -> Bool {
        var copy = stem
        return copy.withUTF8 { bytes in
            let count = bytes.count
            guard count >= 3 else { return false }

            @inline(__always) func lower(_ b: UInt8) -> UInt8 {
                (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
            }
            @inline(__always) func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
            @inline(__always) func isHex(_ b: UInt8) -> Bool {
                (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66)
            }
            @inline(__always) func isLowerAlpha(_ b: UInt8) -> Bool { b >= 0x61 && b <= 0x7A }

            // Non-ASCII names can never match the ASCII hex or prefix+digits patterns.
            for i in 0..<count where bytes[i] >= 0x80 { return false }

            // Reject camera prefixes (case-insensitive ASCII).
            for prefix in cameraPrefixBytes where count >= prefix.count {
                var matched = true
                for j in 0..<prefix.count where lower(bytes[j]) != prefix[j] {
                    matched = false
                    break
                }
                if matched { return false }
            }

            if startsWithDateBytes(bytes) { return false }

            // Pattern 1: ^[0-9a-f]{8,}([-_][0-9a-f]{4,})*$
            do {
                var i = 0
                while i < count && isHex(lower(bytes[i])) { i += 1 }
                if i >= 8 {
                    var ok = true
                    while i < count {
                        let sep = bytes[i]
                        guard sep == 0x2D || sep == 0x5F else { ok = false; break }   // '-' or '_'
                        i += 1
                        let start = i
                        while i < count && isHex(lower(bytes[i])) { i += 1 }
                        if i - start < 4 { ok = false; break }
                    }
                    if ok { return true }
                }
            }

            // Pattern 2: ^[a-z]{0,16}[-_. ]?\d{3,}([-_.]\d+)*$
            var i = 0
            while i < count && isLowerAlpha(lower(bytes[i])) { i += 1 }
            guard i <= 16 else { return false }
            if i < count {
                let c = bytes[i]
                if c == 0x2D || c == 0x5F || c == 0x2E || c == 0x20 { i += 1 }   // '-', '_', '.', ' '
            }
            let digitsStart = i
            while i < count && isDigit(bytes[i]) { i += 1 }
            guard i - digitsStart >= 3 else { return false }
            while i < count {
                let sep = bytes[i]
                guard sep == 0x2D || sep == 0x5F || sep == 0x2E else { return false }   // '-', '_', '.'
                i += 1
                let groupStart = i
                while i < count && isDigit(bytes[i]) { i += 1 }
                guard i > groupStart else { return false }
            }
            return true
        }
    }

    /// A name that starts with a date (year, month and day, with or without separators), as phone cameras write them.
    static func startsWithDate(_ name: String) -> Bool {
        var copy = name
        return copy.withUTF8 { startsWithDateBytes($0) }
    }

    private static func startsWithDateBytes(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = bytes.count
        guard count >= 8 else { return false }
        @inline(__always) func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
        @inline(__always) func isDateSep(_ b: UInt8) -> Bool { b == 0x2D || b == 0x5F || b == 0x2E }   // '-', '_', '.'

        // (19|20)\d{2}
        let b0 = bytes[0], b1 = bytes[1]
        guard (b0 == 0x31 && b1 == 0x39) || (b0 == 0x32 && b1 == 0x30) else { return false }
        guard isDigit(bytes[2]), isDigit(bytes[3]) else { return false }
        var i = 4
        if i < count && isDateSep(bytes[i]) { i += 1 }
        // (0[1-9]|1[0-2])
        guard i + 1 < count, isDigit(bytes[i]), isDigit(bytes[i + 1]) else { return false }
        let month = Int(bytes[i] - 0x30) * 10 + Int(bytes[i + 1] - 0x30)
        guard month >= 1 && month <= 12 else { return false }
        i += 2
        if i < count && isDateSep(bytes[i]) { i += 1 }
        // (0[1-9]|[12]\d|3[01])
        guard i + 1 < count, isDigit(bytes[i]), isDigit(bytes[i + 1]) else { return false }
        let day = Int(bytes[i] - 0x30) * 10 + Int(bytes[i + 1] - 0x30)
        guard day >= 1 && day <= 31 else { return false }
        i += 2
        // ([-_. (]|$)
        if i == count { return true }
        let next = bytes[i]
        return isDateSep(next) || next == 0x20 || next == 0x28   // ' ' or '('
    }

    /// Folders with hundreds of same-kind, machine-named media files: training data, not your stuff.
    /// They're skipped (and reported) instead of being indexed silently. Roots you pick yourself are never datasets.
    static func datasetFolders(_ files: [(folder: String, stem: String, kind: FileKind)], roots: Set<String>,
                               minimum: Int = 300) -> [String: Int] {
        datasetFolderKinds(files, roots: roots, minimum: minimum).counts
    }

    /// Per-`(folder, kind)` dataset detection so a folder of machine-named audio clips does not drop unrelated personal
    /// photos sitting in the same folder.
    static func datasetFolderKinds(_ files: [(folder: String, stem: String, kind: FileKind)], roots: Set<String>,
                                   minimum: Int = 300) -> (counts: [String: Int], folderKinds: [String: Set<FileKind>]) {
        #if os(Windows)
        let normalizedRoots = Set(roots.map { FolderSelection.normalizedPath($0).lowercased() })
        #else
        let normalizedRoots = Set(roots.map { FolderSelection.normalizedPath($0) })
        #endif
        struct GroupKey: Hashable {
            let folder: String
            let kind: FileKind
        }
        var groups: [GroupKey: [String]] = [:]
        for file in files where [.image, .audio, .video].contains(file.kind) {
            let normFolder = FolderSelection.normalizedPath(file.folder)
            #if os(Windows)
            let rootKey = normFolder.lowercased()
            #else
            let rootKey = normFolder
            #endif
            guard !normalizedRoots.contains(rootKey) else { continue }
            groups[GroupKey(folder: normFolder, kind: file.kind), default: []].append(file.stem)
        }
        var counts: [String: Int] = [:]
        var folderKinds: [String: Set<FileKind>] = [:]
        for (key, stems) in groups where stems.count >= minimum {
            let machine = stems.filter(looksMachineNamed).count
            if Double(machine) / Double(stems.count) >= 0.7 {
                counts[key.folder, default: 0] += stems.count
                folderKinds[key.folder, default: []].insert(key.kind)
            }
        }
        return (counts, folderKinds)
    }
}
