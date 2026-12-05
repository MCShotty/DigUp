#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation

/// The EmbeddingGemma 2 files the app runs: ggml-org's Q8_0 GGUF conversion at one pinned revision of the repo (made
/// from google/embeddinggemma-2 at 914f7f8, the weights the mlx-vlm reference runs). Never the F16 files: the model's
/// activations overflow float16.
///
/// The app downloads them on first launch (`ModelDownload`) and the helper loads them (`LlamaModels`); this is what
/// both agree on.
public enum ModelFiles {
    public static let repository = "ggml-org/embeddinggemma-2-GGUF"
    public static let revision = "bfcd298762cc34d0357ece5ebdd31791a3a374d8"

    public struct File: Sendable, Equatable {
        public let name: String
        public let bytes: Int64
        public let sha256: String
        public let repository: String
        public let revision: String
        public let directURL: URL?

        public init(name: String, bytes: Int64, sha256: String,
                    repository: String = ModelFiles.repository,
                    revision: String = ModelFiles.revision,
                    directURL: URL? = nil) {
            self.name = name
            self.bytes = bytes
            self.sha256 = sha256
            self.repository = repository
            self.revision = revision
            self.directURL = directURL
        }

        /// Download address for this file (direct URL if provided, else Hugging Face at its pinned revision).
        public var url: URL {
            directURL ?? URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(name)")!
        }
    }

    /// The text model (310 MB): all that queries need.
    public static let text = File(name: "embeddinggemma-2-Q8_0.gguf", bytes: 309_855_456,
                                  sha256: "2188ac1deca4b77dffefd603c2776a9d76d9d74ec01841392982ebb840b09135")
    /// The image and audio encoders (555 MB).
    public static let media = File(name: "mmproj-embeddinggemma-2-Q8_0.gguf", bytes: 554_821_024,
                                   sha256: "c4a8a52691ecef40618438928bdf9e68379b854e24166f292592353db0aab64f")
    /// In download order.
    public static let all = [text, media]
    public static let totalBytes = all.reduce(0) { $0 + $1.bytes }

    /// LiteRT-LM EmbeddingGemma 2 bundles for Intel NPU (OpenVINO backend).
    public enum IntelNPU {
        public static let repository = "litert-community/embeddinggemma-2-740m-litert-lm"
        public static let revision = "66011bd4f00a8b36a1d3c4ae7bf908b4891b4881"

        /// Pre-compiled AOT bundle for Intel Core Ultra Series 3 (Panther Lake) NPU (856 MB).
        public static let pantherLake = File(
            name: "embeddinggemma-2-740m_Intel_PTL.litertlm",
            bytes: 856_410_804,
            sha256: "7cdcd24f08947aa9ad46d6e4d43caa4ee8b146d3c37d7c51248302b56902ae51",
            repository: repository,
            revision: revision
        )

        /// Uncompiled NPU bundle compiled on-device via OpenVINO for Intel Core Ultra Series 1/2/3 NPUs (570 MB).
        public static let uncompiled = File(
            name: "embeddinggemma-2-740m_NPU_Uncompiled.litertlm",
            bytes: 569_641_652,
            sha256: "9cb5b084e34dc528f43c947eec81eff020be0dc79ce155f2497c3f2efa92e94f",
            repository: repository,
            revision: revision
        )

        /// Picks the right `.litertlm` bundle for the detected Intel NPU generation (or `$DIGUP_NPU_MODEL` override).
        public static func file(for generation: DigUpKit.IntelNPU.Generation,
                                environment: [String: String] = ProcessInfo.processInfo.environment) -> File {
            if let chosen = environment["DIGUP_NPU_MODEL"]?.lowercased() {
                if chosen == "ptl" || chosen == "pantherlake" { return pantherLake }
                if chosen == "uncompiled" { return uncompiled }
            }
            return generation.usesPrecompiledPTL ? pantherLake : uncompiled
        }

        /// Locates an installed `.litertlm` bundle in `folders` (or an explicit file path in `$DIGUP_NPU_MODEL`).
        public static func locate(in folders: [URL],
                                  preferred generation: DigUpKit.IntelNPU.Generation = .generic,
                                  environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
            if let explicit = environment["DIGUP_NPU_MODEL"], !explicit.isEmpty,
               explicit.lowercased() != "ptl", explicit.lowercased() != "uncompiled",
               explicit.lowercased() != "pantherlake" {
                let url = URL(fileURLWithPath: explicit)
                if FileManager.default.fileExists(atPath: url.path) { return url }
            }
            let preferred = file(for: generation, environment: environment)
            let fallback = preferred == pantherLake ? uncompiled : pantherLake
            for file in [preferred, fallback] {
                for folder in folders {
                    let url = folder.appendingPathComponent(file.name)
                    if FileManager.default.fileExists(atPath: url.path) { return url }
                }
                if let cached = ModelFiles.cachedCopy(of: file) { return cached }
            }
            return nil
        }
    }

    /// Where the app keeps them (`AppPaths`).
    public static let installed = AppPaths.applicationSupport.appendingPathComponent("Models")

    /// A pinned revision's folder in the Hugging Face cache (`hf download` puts the files there): `$HF_HUB_CACHE`,
    /// `$HF_HOME/hub`, or `~/.cache/huggingface/hub`.
    public static func huggingFaceSnapshot(repository: String = ModelFiles.repository,
                                           revision: String = ModelFiles.revision) -> URL {
        let environment = ProcessInfo.processInfo.environment
        let hub = environment["HF_HUB_CACHE"].map { URL(fileURLWithPath: $0) }
            ?? environment["HF_HOME"].map { URL(fileURLWithPath: $0).appendingPathComponent("hub") }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/huggingface/hub")
        return hub.appendingPathComponent("models--\(repository.replacingOccurrences(of: "/", with: "--"))/snapshots/\(revision)")
    }

    /// The pinned GGUF revision's folder in the Hugging Face cache.
    public static var huggingFaceSnapshot: URL {
        huggingFaceSnapshot(repository: repository, revision: revision)
    }

    /// `file` in the Hugging Face cache, when it's there at the right size (its checksum is for the caller to check).
    public static func cachedCopy(of file: File) -> URL? {
        let url = huggingFaceSnapshot(repository: file.repository, revision: file.revision)
            .appendingPathComponent(file.name).resolvingSymlinksInPath()
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        return size == file.bytes ? url : nil
    }

    /// The files that aren't in `folder` yet. Only verified files get their final name, so being there is enough.
    public static func missing(in folder: URL, files: [File] = all) -> [File] {
        files.filter { !FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.name).path) }
    }

    /// The SHA-256 of a file as lowercase hex, read in 8 MB pieces (a 555 MB file takes about half a second).
    public static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let done = try autoreleasepool { () -> Bool in
                guard let data = try handle.read(upToCount: 8 << 20), !data.isEmpty else { return true }
                hasher.update(data: data)
                return false
            }
            if done { break }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
