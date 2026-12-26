import DigUpKit
import Foundation

/// Where the EmbeddingGemma 2 files for llama.cpp are (see `ModelFiles` for which files, and why Q8_0).
public struct LlamaModels: Sendable {
    public static let repository = ModelFiles.repository
    public static let revision = ModelFiles.revision
    /// The text part (310 MB): all that queries need.
    public static let textFile = ModelFiles.text.name
    /// The image and audio encoders (555 MB).
    public static let mediaFile = ModelFiles.media.name

    public let text: URL
    /// Nil while only the text part is there.
    public let media: URL?

    /// The folders to look in, first match wins. `$DIGUP_MODELS` is the app's choice and the only place it looks
    /// then: the developer's Hugging Face cache mustn't hide a download that's missing. Without it (the CLI):
    /// Application Support, then the Hugging Face cache.
    public static var folders: [URL] {
        if let chosen = IntelNPUBootstrap.envValue("DIGUP_MODELS")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !chosen.isEmpty {
            return [URL(fileURLWithPath: chosen)]
        }
        return [ModelFiles.installed, ModelFiles.huggingFaceSnapshot]
    }

    /// Locates the model files across `folders`, preferring the first folder containing both `text` and `media`,
    /// then pairing `text` with `media` from any fallback folder before returning `media: nil`. Missing files are a
    /// `WorkerError`, so an indexing run stops and its files stay pending.
    public static func locate() throws -> LlamaModels {
        try locate(in: folders)
    }

    public static func locate(in folders: [URL]) throws -> LlamaModels {
        let fm = FileManager.default
        for folder in folders {
            let text = folder.appendingPathComponent(textFile)
            let media = folder.appendingPathComponent(mediaFile)
            if fm.fileExists(atPath: text.path), fm.fileExists(atPath: media.path) {
                return LlamaModels(text: text, media: media)
            }
        }
        if let firstText = folders.map({ $0.appendingPathComponent(textFile) })
            .first(where: { fm.fileExists(atPath: $0.path) }) {
            let fallbackMedia = folders.map({ $0.appendingPathComponent(mediaFile) })
                .first(where: { fm.fileExists(atPath: $0.path) })
            return LlamaModels(text: firstText, media: fallbackMedia)
        }
        throw WorkerError.notFound("no \(textFile) in " + folders.map(\.path).joined(separator: ", ")
            + "; get it with: hf download \(repository) \(textFile) \(mediaFile) --revision \(revision)")
    }

    /// Both files are there, so indexing can run (checked without loading anything).
    public static var complete: Bool {
        (try? locate())?.media != nil
    }
}
