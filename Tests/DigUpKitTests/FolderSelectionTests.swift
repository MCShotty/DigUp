import Foundation
import Testing
@testable import DigUpKit

@Suite struct FolderSelectionTests {
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUpTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return URL(fileURLWithPath: FolderSelection.realPath(url.path))   // /private/var/…, as crawls report it
    }()

    @Test func uncheckingASubfolderSkipsIt() {
        var selection = FolderSelection(chosen: ["/D"])
        selection.setSubfolder("/D/Courses", on: false)
        #expect(selection.skipped == ["/D/Courses"])
        #expect(selection.mark("/D") == .mixed)
        #expect(!selection.isSearched("/D/Courses/week1.mp4"))
        #expect(selection.isSearched("/D/Books/a.pdf"))
        selection.setFolder("/D", on: true)   // a click on a mixed checkbox: all of it
        #expect(selection.skipped.isEmpty)
        #expect(selection.mark("/D") == .on)
    }

    @Test func checkingASubfolderChoosesItAlone() {
        var selection = FolderSelection()
        selection.setSubfolder("/D/Receipts", on: true)
        #expect(selection.chosen == ["/D/Receipts"])
        #expect(selection.mark("/D") == .mixed)
        #expect(selection.isSearched("/D/Receipts/may.pdf"))
        #expect(!selection.isSearched("/D/other.pdf"))
        #expect(selection.folders == ["/D/Receipts"])
        selection.setFolder("/D", on: true)
        #expect(selection.chosen == ["/D"])   // the subfolder is covered now
        selection.setFolder("/D", on: false)
        #expect(selection.chosen.isEmpty)
        #expect(selection.mark("/D") == .off)
    }

    @Test func uncheckingAFolderDropsItsSubfolderChoicesButNotDeeperSkips() {
        var selection = FolderSelection(chosen: ["/D"], skipped: ["/D/A", "/D/B/old"])
        selection.setFolder("/D", on: false)
        #expect(selection.chosen.isEmpty)
        #expect(selection.skipped == ["/D/B/old"])
        #expect(selection.effectiveSkips.isEmpty)   // nothing around it is searched
    }

    @Test func aChosenFolderInsideASkippedOneIsSearchedWhole() {
        var selection = FolderSelection(chosen: ["/D"], skipped: ["/D/Media"])
        selection.setSubfolder("/D/Media/Courses", on: true)
        #expect(selection.chosen == ["/D", "/D/Media/Courses"])
        #expect(selection.isSearched("/D/Media/Courses/week1/a.mp4"))
        #expect(!selection.isSearched("/D/Media/film.mp4"))
        #expect(selection.folders == ["/D", "/D/Media/Courses"])   // not covered by /D: Media is skipped
        selection.setSubfolder("/D/Media/Courses/old", on: false)
        #expect(!selection.isSearched("/D/Media/Courses/old/b.mp4"))
    }

    @Test func aHiddenFolderChosenInsideAChosenOneStays() {
        var selection = FolderSelection(chosen: ["/h/Videos"])
        selection.setSubfolder("/h/Videos/.gallery", on: true)
        #expect(selection.chosen == ["/h/Videos", "/h/Videos/.gallery"])
        #expect(selection.folders == ["/h/Videos", "/h/Videos/.gallery"])
        #expect(selection.isSearched("/h/Videos/.gallery/clip.mp4"))
        #expect(!selection.isSearched("/h/Videos/.cache/thumb.jpg"))   // the walk of Videos never gets there
        #expect(FolderSelection(chosen: ["/h/app/node_modules"]).isSearched("/h/app/node_modules/x/readme.md"))
        #expect(!FolderSelection(chosen: ["/h/app"]).isSearched("/h/app/node_modules/x/readme.md"))
        #expect(!FolderSelection(chosen: ["/h"]).isSearched("/h/Scans.noindex/page.pdf"))
    }

    @Test func crawlsReadAChosenHiddenFolderBesideItsParent() throws {
        let videos = folder.appendingPathComponent("Videos")
        for (path, text) in [("Videos/trip.txt", "trip"), ("Videos/.gallery/clip.txt", "clip"),
                             ("Videos/.cache/thumb.txt", "thumb")] {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        let names = Crawler.crawl([videos, videos.appendingPathComponent(".gallery")], options: IndexOptions()).candidates
            .map { ($0.path as NSString).lastPathComponent }.sorted()
        #expect(names == ["clip.txt", "trip.txt"])
    }

    @Test func foldersInsideAnotherChosenOneAreCovered() {
        let selection = FolderSelection(chosen: ["/D/A", "/D", "/E"])
        #expect(selection.folders == ["/D", "/E"])
        #expect(selection.searchedAs("/D/A/x.png") == "/D/A")   // the closest
    }

    @Test func keptFoldersStayWhateverIsClicked() {
        var selection = FolderSelection(kept: ["/D/Receipts"])
        #expect(selection.mark("/D") == .mixed)
        selection.setFolder("/D", on: true)
        #expect(selection.folders == ["/D"])
        selection.setFolder("/D", on: false)
        #expect(selection.folders == ["/D/Receipts"])
        #expect(selection.mark("/D") == .mixed)
    }

    @Test func checkingASkippedFolderTakesTheSkipBack() {
        var selection = FolderSelection(skipped: ["/H/Movies"], kept: ["/H"])
        #expect(!selection.isSearched("/H/Movies"))
        selection.setFolder("/H/Movies", on: true)
        #expect(selection.skipped.isEmpty)
        #expect(selection.chosen.isEmpty)   // searched as part of /H again
        selection.setFolder("/H/Movies", on: false)
        #expect(selection.skipped == ["/H/Movies"])
    }

    @Test func pathsAreComparedByWholeNames() {
        #expect(!FolderSelection.isInside("/a/bc", "/a/b"))
        #expect(FolderSelection.isInside("/a/b/c", "/a/b"))
        #expect(!FolderSelection(chosen: ["/a/b"]).isSearched("/a/bc/x"))
    }

    @Test func crawlsLeaveSkipsOutButWalkChosenFoldersInsideThem() throws {
        let downloads = folder.appendingPathComponent("D")
        let courses = downloads.appendingPathComponent("Media/Courses")
        for (path, text) in [("D/top.txt", "top"), ("D/Media/film.txt", "film"),
                             ("D/Media/Courses/week1.txt", "week one"), ("D/Media/Courses/Old/old.txt", "old")] {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        var options = IndexOptions()
        options.excludedFolders = [downloads.appendingPathComponent("Media").path, courses.appendingPathComponent("Old").path]
        let names = Crawler.crawl([downloads, courses], options: options).candidates
            .map { ($0.path as NSString).lastPathComponent }.sorted()
        #expect(names == ["top.txt", "week1.txt"])
    }

    @Test func estimatesComeBySubfolder() throws {
        for path in ["F/A/a.txt", "F/A/deeper/b.txt", "F/B/c.txt", "F/loose.txt"] {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(String(repeating: "words ", count: 1000).utf8).write(to: url)
        }
        let root = folder.appendingPathComponent("F")
        let candidates = Crawler.crawl([root], options: IndexOptions()).candidates
        let parts = Estimator.estimates(bySubfolder: candidates, of: root.path, options: IndexOptions())
        #expect(Set(parts.keys) == [root.path, root.path + "/A", root.path + "/B"])
        #expect(parts[root.path + "/A"]?.files[.doc] == 2)
        let whole = Estimator.estimate(candidates, options: IndexOptions())
        #expect(abs(parts.values.reduce(Estimate(), +).seconds - whole.seconds) < 1e-9)
    }

    @Test func subfoldersAreNamedAsTheFolderWasGiven() throws {
        let file = folder.appendingPathComponent("F/A/a.txt")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("notes".utf8).write(to: file)
        // /var/folders/…: what standardizedFileURL makes of the real /private/var/folders/…
        let given = folder.appendingPathComponent("F").standardizedFileURL
        #expect(!given.path.hasPrefix("/private"))
        let candidates = Crawler.crawl([given], options: IndexOptions()).candidates
        let parts = Estimator.estimates(bySubfolder: candidates, of: given.path, options: IndexOptions())
        #expect(Array(parts.keys) == [given.path + "/A"])
        var options = IndexOptions()
        options.excludedFolders = [given.path + "/A"]
        #expect(Crawler.crawl([given], options: options).candidates.isEmpty)
    }

    @Test func filesUnderNestedFoldersComeOnce() throws {
        let store = try IndexStore(directory: folder.appendingPathComponent("index"))
        try store.insert(Candidate(path: "/D/Media/Courses/a.mp4", kind: .video, size: 1, mtime: 1, inode: 1, device: 1))
        #expect(try store.files(under: ["/D", "/D/Media/Courses"]).count == 1)
    }

    @Test func filesNamedLikeSkippedFoldersAreStillSearched() throws {
        let dir = folder.appendingPathComponent("named-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let podsFile = dir.appendingPathComponent("Pods")
        let noindexFile = dir.appendingPathComponent("notes.noindex")
        try Data("hello".utf8).write(to: podsFile)
        try Data("hello".utf8).write(to: noindexFile)
        let selection = FolderSelection(chosen: [dir.path])
        #expect(selection.isSearched(podsFile.path))
        #expect(selection.isSearched(noindexFile.path))
    }

    #if !os(Windows)
    @Test func isSearchedMatchesRealPathsUnderSymlinkedRoot() throws {
        let base = folder.appendingPathComponent("sym-\(UUID().uuidString)")
        let target = base.appendingPathComponent("target")
        let link = base.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: target.appendingPathComponent("Private"), withIntermediateDirectories: true)
        let kept = target.appendingPathComponent("report.pdf")
        let secret = target.appendingPathComponent("Private/secret.pdf")
        try Data("ok".utf8).write(to: kept)
        try Data("shh".utf8).write(to: secret)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let skipped = [link.appendingPathComponent("Private").path]
        #expect(FolderSelection.isSearched(kept.path, folders: [link.path], skipped: skipped))
        #expect(!FolderSelection.isSearched(secret.path, folders: [link.path], skipped: skipped))
    }
    #endif

    #if os(macOS)
    @Test func choosingHomeDoesNotDropICloudDriveInLibrary() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let icloud = home + "/Library/Mobile Documents/com~apple~CloudDocs"
        let selection = FolderSelection(chosen: [home, icloud])
        #expect(selection.folders.contains(home))
        #expect(selection.folders.contains(icloud))
        #expect(!FolderSelection.reaches(icloud + "/notes.md", from: home))
        #expect(FolderSelection.reaches(icloud + "/notes.md", from: icloud))
    }
    #endif

    @Test func estimatorHandlesRootSlashWithoutDoubleSlash() {
        let candidates = [
            Candidate(path: "/alpha/a.txt", kind: .doc, size: 2000, mtime: 1, inode: 1, device: 1),
            Candidate(path: "/beta/sub/b.txt", kind: .doc, size: 2000, mtime: 1, inode: 2, device: 1),
        ]
        let bySub = Estimator.estimates(bySubfolder: candidates, of: "/", options: IndexOptions())
        #expect(Set(bySub.keys) == ["/alpha", "/beta"])
        #expect(bySub["/alpha"]?.files[.doc] == 1)
        #expect(bySub["/beta"]?.files[.doc] == 1)
    }

    @Test func matcherMatchesFolderSelectionRulesWithoutStat() {
        let matcher = FolderSelection.Matcher(
            folders: ["/D", "/D/Media/Courses", "/h/app"],
            skipped: ["/D/Media", "/D/Media/Courses/Old"]
        )
        #expect(matcher.isSearched("/D/Books/a.pdf", isFile: true))
        #expect(!matcher.isSearched("/D/Media/film.mp4", isFile: true))
        #expect(matcher.isSearched("/D/Media/Courses/week1.mp4", isFile: true))
        #expect(!matcher.isSearched("/D/Media/Courses/Old/archived.mp4", isFile: true))
        // File named like a skipped developer folder is searched when `isFile: true`, skipped as a folder when `false`.
        #expect(matcher.isSearched("/h/app/Pods", isFile: true))
        #expect(!matcher.isSearched("/h/app/Pods", isFile: false))
        #expect(!matcher.isSearched("/h/app/node_modules/pkg/a.txt", isFile: true))
        #expect(!matcher.isSearched("/h/app/.hidden/a.txt", isFile: true))
    }

    @Test func windowsPathNormalizationHandlesLeadingSlashAndBareDrive() {
        #expect(FolderSelection.normalizeWindowsPath("/C:/Users/me/") == "C:/Users/me")
        #expect(FolderSelection.normalizeWindowsPath("/C:/") == "C:/")
        #expect(FolderSelection.normalizeWindowsPath("/C:") == "C:/")
        #expect(FolderSelection.normalizeWindowsPath("C:") == "C:/")
        #expect(FolderSelection.normalizeWindowsPath("C:\\") == "C:/")
        #expect(FolderSelection.normalizeWindowsPath("C:\\Users\\me\\Docs\\") == "C:/Users/me/Docs")
    }

    #if !os(Windows)
    @Test func danglingSymlinkAndSymlinkSpellingsResolveCleanly() throws {
        let base = folder.appendingPathComponent("sym-spell-\(UUID().uuidString)")
        let target = base.appendingPathComponent("target")
        let link = base.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: target.appendingPathComponent("Private"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        // Selection combining symlink & target spellings deduplicates roots, keeps skips, and resolves searchedAs.
        let selection = FolderSelection(
            chosen: [link.path, target.path, target.appendingPathComponent("Sub").path],
            skipped: [target.appendingPathComponent("Private").path]
        )
        #expect(selection.folders == [link.path])
        #expect(selection.effectiveSkips == [target.appendingPathComponent("Private").path])
        #expect(selection.searchedAs(target.appendingPathComponent("report.pdf").path) != nil)

        // Matcher honors symlink spellings as well.
        let matcher = FolderSelection.Matcher(folders: [link.path], skipped: [link.appendingPathComponent("Private").path])
        #expect(matcher.isSearched(target.appendingPathComponent("report.pdf").path, isFile: true))
        #expect(!matcher.isSearched(target.appendingPathComponent("Private/secret.pdf").path, isFile: true))

        // Dangling symlink (absolute and relative) still resolves to its intended target.
        let relLink = base.appendingPathComponent("rel_link")
        try FileManager.default.createSymbolicLink(atPath: relLink.path, withDestinationPath: "./missing_drive/../gone/Photos")
        #expect(FolderSelection.realPath(relLink.path) == base.appendingPathComponent("gone/Photos").path)

        try FileManager.default.removeItem(at: target)
        #expect(FolderSelection.realPath(link.path) == target.path)
        #expect(FolderSelection.realPath(link.appendingPathComponent("Trips").path)
                == target.appendingPathComponent("Trips").path)

        // Symlink loop does not hang and falls back to the input path.
        let loopA = base.appendingPathComponent("loopA")
        let loopB = base.appendingPathComponent("loopB")
        try FileManager.default.createSymbolicLink(atPath: loopA.path, withDestinationPath: loopB.path)
        try FileManager.default.createSymbolicLink(atPath: loopB.path, withDestinationPath: loopA.path)
        #expect(FolderSelection.realPath(loopA.path) == loopA.path)
    }
    #endif

    @Test func estimatorFastParsesWAVAndFLACHeadersInParallel() throws {
        let dir = folder.appendingPathComponent("media-est-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Minimal 16 kHz mono 16-bit PCM WAV header declaring 32,000 bytes/s and 64,000 bytes of data (2.0 s).
        func makeWAV(_ name: String, seconds: Int) throws -> URL {
            let url = dir.appendingPathComponent(name)
            var bytes = Data()
            let byteRate: UInt32 = 32_000
            let dataSize = byteRate * UInt32(seconds)
            let riffSize = 36 + dataSize
            bytes.append(contentsOf: "RIFF".utf8)
            withUnsafeBytes(of: riffSize.littleEndian) { bytes.append(contentsOf: $0) }
            bytes.append(contentsOf: "WAVEfmt ".utf8)
            withUnsafeBytes(of: UInt32(16).littleEndian) { bytes.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(1).littleEndian) { bytes.append(contentsOf: $0) }    // PCM
            withUnsafeBytes(of: UInt16(1).littleEndian) { bytes.append(contentsOf: $0) }    // mono
            withUnsafeBytes(of: UInt32(16_000).littleEndian) { bytes.append(contentsOf: $0) }
            withUnsafeBytes(of: byteRate.littleEndian) { bytes.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(2).littleEndian) { bytes.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(16).littleEndian) { bytes.append(contentsOf: $0) }
            bytes.append(contentsOf: "data".utf8)
            withUnsafeBytes(of: dataSize.littleEndian) { bytes.append(contentsOf: $0) }
            try bytes.write(to: url)
            return url
        }

        let wav1 = try makeWAV("a.wav", seconds: 10)
        let wav2 = try makeWAV("b.wav", seconds: 25)
        #expect(abs((Estimator.fastHeaderDuration(of: wav1.path) ?? 0) - 10.0) < 1e-6)
        #expect(abs((Estimator.fastHeaderDuration(of: wav2.path) ?? 0) - 25.0) < 1e-6)

        // Minimal FLAC STREAMINFO header: 44100 Hz, 441000 samples (10.0 s).
        let flac = dir.appendingPathComponent("c.flac")
        var flacBytes = Data("fLaC".utf8)
        flacBytes.append(contentsOf: [0x80, 0x00, 0x00, 0x22])   // last block, type 0 (STREAMINFO), length 34
        flacBytes.append(contentsOf: [UInt8](repeating: 0, count: 10))
        // 20-bit sampleRate = 44100 (0x0AC44), 3-bit channels-1 = 0, 5-bit bps-1 = 15, 36-bit samples = 441000 (0x00006BAA8)
        flacBytes.append(contentsOf: [0x0A, 0xC4, 0x40, 0xF0, 0x00, 0x06, 0xBA, 0xA8])
        flacBytes.append(contentsOf: [UInt8](repeating: 0, count: 16))
        try flacBytes.write(to: flac)
        #expect(abs((Estimator.fastHeaderDuration(of: flac.path) ?? 0) - 10.0) < 1e-6)

        #if !canImport(UniformTypeIdentifiers)
        let candidates = [wav1, wav2, flac].enumerated().map { idx, url in
            Candidate(path: url.path, kind: .audio, size: 100, mtime: 1, inode: UInt64(idx + 1), device: 1)
        }
        let est = Estimator.estimate(candidates, options: IndexOptions())
        #expect(abs(est.audioSeconds - 45.0) < 1e-6)
        #endif
    }

    @Test func estimatorRejectsCorrupt64BitMP4AtomSizesWithoutOverflow() throws {
        let dir = folder.appendingPathComponent("mp4-overflow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Top-level atom after ftyp with size32 == 1 and 64-bit atomSize == UInt64.max.
        let topCorrupt = dir.appendingPathComponent("top_overflow.mp4")
        var topBytes = Data()
        topBytes.append(contentsOf: [0x00, 0x00, 0x00, 0x10])   // 16-byte ftyp atom
        topBytes.append(contentsOf: "ftypisom\0\0\0\0".utf8)
        topBytes.append(contentsOf: [0x00, 0x00, 0x00, 0x01])   // size32 == 1 (64-bit size follows)
        topBytes.append(contentsOf: "free".utf8)
        topBytes.append(contentsOf: [UInt8](repeating: 0xFF, count: 8))   // UInt64.max
        try topBytes.write(to: topCorrupt)
        #expect(Estimator.fastHeaderDuration(of: topCorrupt.path) == nil)

        // Child atom inside moov with size32 == 1 and 64-bit cSize == UInt64.max.
        let childCorrupt = dir.appendingPathComponent("child_overflow.mp4")
        var childBytes = Data()
        childBytes.append(contentsOf: [0x00, 0x00, 0x00, 0x18])   // 24-byte moov atom (8 hdr + 16 child)
        childBytes.append(contentsOf: "moov".utf8)
        childBytes.append(contentsOf: [0x00, 0x00, 0x00, 0x01])   // size32 == 1
        childBytes.append(contentsOf: "udta".utf8)
        childBytes.append(contentsOf: [UInt8](repeating: 0xFF, count: 8))   // UInt64.max
        try childBytes.write(to: childCorrupt)
        #expect(Estimator.fastHeaderDuration(of: childCorrupt.path) == nil)
    }
}
