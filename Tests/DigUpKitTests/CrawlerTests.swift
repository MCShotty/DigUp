import Foundation
import Testing
@testable import DigUpKit

/// The crawl's folder rules (`Crawler.crawl`).
@Suite final class CrawlerTests {
    /// In Caches, not the temporary folder: the walk reports /private/var/… for /var/… (see LongFilesTests).
    let folder: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = caches.appendingPathComponent("DigUpTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit { try? FileManager.default.removeItem(at: folder) }

    @discardableResult
    func write(_ path: String, _ text: String = "x") throws -> URL {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: false, encoding: .utf8)
        return url
    }

    func names(_ report: CrawlReport) -> [String] {
        report.candidates.map { String($0.path.dropFirst(folder.path.count + 1)) }.sorted()
    }

    @Test func aChosenFolderIsReadWholeAndProjectsInsideItAreNot() throws {
        try write("package.json", "{}")          // a marker in the chosen folder itself (a home folder in git)
        try write("notes.md", "notes")
        try write("Screenshot 2026-10-19 at 10.00.00.png")
        try write("app/package.json", "{}")      // a project found inside: only its screenshots count
        try write("app/readme.md", "readme")
        try write("app/Screenshot 2026-10-19 at 10.01.00.png")
        let report = Crawler.crawl([folder], options: IndexOptions())
        #expect(names(report) == ["Screenshot 2026-10-19 at 10.00.00.png", "app/Screenshot 2026-10-19 at 10.01.00.png",
                                  "notes.md"])
        #expect(report.skipped["inside a code project"] == 1)
        #expect(report.leftOut[folder.path]?["inside a code project"] == 1)
        #expect(report.leftOut[folder.path]?["code or data file"] == 2)   // the two package.json files
    }

    @Test func explicitlyChosenProjectInsideParentRootIsReadWhole() throws {
        try write("app/package.json", "{}")
        try write("app/docs/guide.md", "guide")
        try write("other/package.json", "{}")
        try write("other/readme.md", "readme")
        let app = folder.appendingPathComponent("app")
        let report = Crawler.crawl([folder, app], options: IndexOptions())
        #expect(names(report) == ["app/docs/guide.md"])
        #expect(report.skipped["inside a code project"] == 1)
    }

    #if !os(Windows)
    @Test func overlappingSymlinkedRootsAreDeduplicatedWithoutDoubleCounting() throws {
        let target = folder.appendingPathComponent("real")
        let link = folder.appendingPathComponent("link")
        try write("real/notes.md", "hello")
        try write("real/blob.xyz", "ignored")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let report = Crawler.crawl([target, link], options: IndexOptions())
        #expect(report.candidates.count == 1)
        #expect(report.skipped["other type"] == 1)
    }

    @Test(.enabled(if: FileSystem.git != nil)) func symlinkedCodeRootStillFollowsGitignore() throws {
        let repo = folder.appendingPathComponent("repo")
        let link = folder.appendingPathComponent("repo-link")
        try write("repo/.gitignore", "ignored.py\n")
        try write("repo/keep.py", "print(1)\n")
        try write("repo/ignored.py", "print(2)\n")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: FileSystem.git!)
        process.arguments = ["-C", repo.path, "init", "-q"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: repo)

        var options = IndexOptions()
        options.code = true
        let report = Crawler.crawl([link], options: options)
        let files = report.candidates.map { ($0.path as NSString).lastPathComponent }
        #expect(files == ["keep.py"])
        #expect(report.skipped["ignored by git"] == 1)
    }
    #endif

    @Test func datasetFolderDropsOnlyMachineNamedKindAndKeepsPersonalPhotos() throws {
        for i in 0..<305 {
            try write(String(format: "mixed/clip_%06d.wav", i), "wav")
        }
        try write("mixed/family_dinner.jpg", "jpg")
        try write("mixed/vacation_kyoto.jpg", "jpg")

        let report = Crawler.crawl([folder], options: IndexOptions())
        let kept = names(report)
        #expect(kept == ["mixed/family_dinner.jpg", "mixed/vacation_kyoto.jpg"])
        #expect(report.skipped["dataset"] == 305)
        #expect(report.datasets.values.reduce(0, +) == 305)
    }

    @Test(.enabled(if: FileSystem.git != nil)) func codeCrawlPrunesGitignoredSubtreeButKeepsForceTrackedFile() throws {
        let repo = folder.appendingPathComponent("mlrepo")
        try write("mlrepo/.gitignore", "checkpoints/\nignored_with_tracked/\n")
        try write("mlrepo/src/train.py", "print('train')\n")
        try write("mlrepo/checkpoints/epoch1/step.py", "x = 1\n")
        try write("mlrepo/ignored_with_tracked/sub/kept.py", "y = 2\n")
        try write("mlrepo/ignored_with_tracked/sub/dropped.py", "z = 3\n")

        func runGit(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: FileSystem.git!)
            process.arguments = ["-C", repo.path] + args
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
        }
        try runGit(["init", "-q"])
        try runGit(["add", "-f", "ignored_with_tracked/sub/kept.py"])

        var options = IndexOptions()
        options.code = true
        let report = Crawler.crawl([repo], options: options)
        let rel = report.candidates.map { String($0.path.dropFirst(repo.path.count + 1)) }.sorted()
        #expect(rel == ["ignored_with_tracked/sub/kept.py", "src/train.py"])
        #expect((report.skippedFolders["ignored by git"] ?? 0) >= 1)
    }
}
