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
        public let remotePath: String
        public let bytes: Int64
        public let sha256: String
        public let repository: String
        public let revision: String
        public let directURL: URL?

        public init(name: String, bytes: Int64, sha256: String,
                    repository: String = ModelFiles.repository,
                    revision: String = ModelFiles.revision,
                    directURL: URL? = nil,
                    remotePath: String? = nil) {
            self.name = name
            self.remotePath = remotePath ?? name
            self.bytes = bytes
            self.sha256 = sha256
            self.repository = repository
            self.revision = revision
            self.directURL = directURL
        }

        /// Download address for this file (direct URL if provided, else Hugging Face at its pinned revision).
        public var url: URL {
            directURL ?? URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(remotePath)")!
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

    /// Native OpenVINO static-shape ONNX EmbeddingGemma 2 files for Intel NPU (Windows & Linux).
    public enum IntelNPU {
        public static let folderName = "intel-npu"

        public static let textRepository = "arankays/embeddinggemma-2-text-int8-cw-onnx"
        public static let textRevision = "1e53edbfc9581825c13a0e057e098418dbab5196"
        public static let visionRepository = "arankays/embeddinggemma-2-vision-static-onnx"
        public static let visionRevision = "16414206c27ee4bc435a7c03467155063fee1d9f"
        public static let audioRepository = "arankays/embeddinggemma-2-audio-static-onnx"
        public static let audioRevision = "c6d60dee133087e72c58a9ac802ad7ef430e30cf"

        /// Combined SHA-256 revision across text, vision, and audio repositories for index fingerprinting
        /// and OpenVINO NPU blob cache keying (matches `MODEL_REVISION` in `digup_npu_worker.py`).
        public static let revision: String = {
            var hasher = SHA256()
            hasher.update(data: Data("\(textRevision):\(visionRevision):\(audioRevision)".utf8))
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }()

        private static func pinned(localName: String, remotePath: String, bytes: Int64, sha256: String,
                                   repository: String, revision: String) -> File {
            File(
                name: "\(folderName)/\(localName)",
                bytes: bytes,
                sha256: sha256,
                repository: repository,
                revision: revision,
                directURL: URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(remotePath)")!,
                remotePath: remotePath
            )
        }

        /// Text backbone (INT8 symmetric per-channel, rotary fixed for OpenVINO) + tokenizer (text-only queries/docs).
        public static let textFiles: [File] = [
            pinned(
                localName: "tokenizer.json",
                remotePath: "tokenizer.json",
                bytes: 32_170_510,
                sha256: "4d777ef5bdc1aa36227abdfb77c3e49e7b9c892d16e1b6bda41c393504828be4",
                repository: textRepository,
                revision: textRevision
            ),
            pinned(
                localName: "model.onnx_data",
                remotePath: "onnx/model.onnx_data",
                bytes: 273_296_384,
                sha256: "5fa7999279f92b8e97dd74dee5478b58b58c2c28bfdcfd343c7e4e4cb4103dd7",
                repository: textRepository,
                revision: textRevision
            ),
            pinned(
                localName: "model_text_q32.onnx",
                remotePath: "onnx/model_text_q32.onnx",
                bytes: 713_465,
                sha256: "8ecbd32473fce1d7805ab4ef8ab9be69d12b3b95639231001cd30054096245bc",
                repository: textRepository,
                revision: textRevision
            ),
            pinned(
                localName: "model_text_d256.onnx",
                remotePath: "onnx/model_text_d256.onnx",
                bytes: 713_467,
                sha256: "65e91c59827cfa791f090dab4b9091ff5a37e5393adb1fd77d6289ef89985049",
                repository: textRepository,
                revision: textRevision
            ),
        ]

        /// Multimodal fusion graphs pairing vision/audio encoder outputs with the text backbone.
        public static let fusionFiles: [File] = [
            pinned(
                localName: "model_image_70.onnx",
                remotePath: "onnx/model_image_70.onnx",
                bytes: 713_473,
                sha256: "ace0ab08bc0a520a470999f1a2afee21e04e4661133d74554337f97737d6d1af",
                repository: textRepository,
                revision: textRevision
            ),
            pinned(
                localName: "model_image_140.onnx",
                remotePath: "onnx/model_image_140.onnx",
                bytes: 713_476,
                sha256: "e160498a7564bfa0f53b37bf648d0d72377206294acd0a4e48334fbea31cb144",
                repository: textRepository,
                revision: textRevision
            ),
            pinned(
                localName: "model_audio_250.onnx",
                remotePath: "onnx/model_audio_250.onnx",
                bytes: 713_476,
                sha256: "fe1196496d5e8db24d2621a2fdd090856a19984398e2d032ec46a38e2c6effb6",
                repository: textRepository,
                revision: textRevision
            ),
        ]

        /// Static-shape vision encoder (70 & 140 soft tokens, shared fp32 weights).
        public static let visionFiles: [File] = [
            pinned(
                localName: "vision_encoder.onnx_data",
                remotePath: "onnx/vision_encoder.onnx_data",
                bytes: 671_026_176,
                sha256: "ca8d28c99feb8129618f141978a27adae25090e0dadb68a30c235e191c01e37e",
                repository: visionRepository,
                revision: visionRevision
            ),
            pinned(
                localName: "vision_encoder_static_70.onnx",
                remotePath: "onnx/vision_encoder_static_70.onnx",
                bytes: 121_269,
                sha256: "6e346989829cb7623878d90f84820be5ec974be391ddf15a0de5782cc925e397",
                repository: visionRepository,
                revision: visionRevision
            ),
            pinned(
                localName: "vision_encoder_static_140.onnx",
                remotePath: "onnx/vision_encoder_static_140.onnx",
                bytes: 121_271,
                sha256: "edfc29b9451ab3da75d8030b55285ec12006438b89d6aa8cd4f9729ffc35d813",
                repository: visionRepository,
                revision: visionRevision
            ),
        ]

        /// Static-shape 10 s INT8 audio encoder.
        public static let audioFiles: [File] = [
            pinned(
                localName: "audio_encoder_static_10s_int8.onnx_data",
                remotePath: "onnx/audio_encoder_static_10s_int8.onnx_data",
                bytes: 295_154_176,
                sha256: "b70b84ac5b467e84e265cc44e0a117d623cdd7f6310e141aa580d03dcccd492e",
                repository: audioRepository,
                revision: audioRevision
            ),
            pinned(
                localName: "audio_encoder_static_10s_int8.onnx",
                remotePath: "onnx/audio_encoder_static_10s_int8.onnx",
                bytes: 240_579,
                sha256: "859067ce6112f3c56240cfb7e6d2db6031954ae5f342a3d1869ea5a06bed1e03",
                repository: audioRepository,
                revision: audioRevision
            ),
        ]

        /// All 12 pinned OpenVINO ONNX files for full multimodal Intel NPU embedding.
        public static let all: [File] = textFiles + fusionFiles + visionFiles + audioFiles

        /// Returns the `intel-npu` model directory once all required OpenVINO ONNX files are present on disk.
        public static func locate(in folders: [URL],
                                  textOnly: Bool = false,
                                  environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
            let required = textOnly ? textFiles : all
            return locate(in: folders, required: required, environment: environment)
        }

        static func locate(in folders: [URL],
                           required: [File],
                           environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
            if let explicit = IntelNPUBootstrap.envValue("DIGUP_NPU_MODEL", in: environment)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty {
                let dir = URL(fileURLWithPath: explicit)
                let fm = FileManager.default
                let ok = required.allSatisfy { file in
                    let candidate = dir.appendingPathComponent(URL(fileURLWithPath: file.name).lastPathComponent)
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue else {
                        return false
                    }
                    return FileFetcher.size(of: candidate) > 0
                }
                if ok { return dir }
            }
            for folder in folders {
                if ModelFiles.missing(in: folder, files: required).isEmpty {
                    return folder.appendingPathComponent(folderName)
                }
            }
            return nil
        }
    }

    /// Where the app keeps them (`AppPaths`).
    public static let installed = AppPaths.applicationSupport.appendingPathComponent("Models")

    /// The Hugging Face hub cache root (`$HF_HUB_CACHE`, `$HF_HOME/hub`, or `~/.cache/huggingface/hub`),
    /// ignoring empty environment variables.
    public static func huggingFaceHub(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let cache = IntelNPUBootstrap.envValue("HF_HUB_CACHE", in: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !cache.isEmpty {
            return URL(fileURLWithPath: cache)
        }
        if let home = IntelNPUBootstrap.envValue("HF_HOME", in: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !home.isEmpty {
            return URL(fileURLWithPath: home).appendingPathComponent("hub")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/huggingface/hub")
    }

    /// A pinned revision's folder in the Hugging Face cache (`hf download` puts the files there): `$HF_HUB_CACHE`,
    /// `$HF_HOME/hub`, or `~/.cache/huggingface/hub`.
    public static func huggingFaceSnapshot(repository: String = ModelFiles.repository,
                                           revision: String = ModelFiles.revision,
                                           environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        huggingFaceHub(environment: environment)
            .appendingPathComponent("models--\(repository.replacingOccurrences(of: "/", with: "--"))/snapshots/\(revision)")
    }

    /// The pinned GGUF revision's folder in the Hugging Face cache.
    public static var huggingFaceSnapshot: URL {
        huggingFaceSnapshot(repository: repository, revision: revision)
    }

    /// `file` in the Hugging Face cache, when it's there at the right size (its checksum is for the caller to check).
    public static func cachedCopy(of file: File,
                                  environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let url = huggingFaceSnapshot(repository: file.repository, revision: file.revision, environment: environment)
            .appendingPathComponent(file.remotePath).resolvingSymlinksInPath()
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        return size == file.bytes ? url : nil
    }

    /// The files that aren't in `folder` yet at their exact expected byte size (rejecting directories and truncated files).
    public static func missing(in folder: URL, files: [File] = all) -> [File] {
        let fm = FileManager.default
        return files.filter { file in
            let url = folder.appendingPathComponent(file.name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return true }
            return FileFetcher.size(of: url) != file.bytes
        }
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
