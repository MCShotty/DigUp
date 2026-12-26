import CLlama
import DigUpKit
import Foundation
#if os(Windows)
import WinSDK
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// EmbeddingGemma 2 on llama.cpp (Metal, CUDA, Vulkan, or CPU), in this process: the image and audio encoders (mtmd)
/// feed the text model, and its mean-pooled, L2-normalized output is the vector.
///
/// Inputs are framed as the reference (mlx-vlm, transformers) frames them: `<bos> text <eos>`,
/// `<bos> <|image> soft tokens <image|> <eos>` and the same for audio. The model is non-causal with no KV cache, so
/// each input, token ids and encoder rows together, goes through one `llama_process` call, as llama-server's mixed
/// batches do. Measured against mlx-vlm bf16: cosine ≥ 0.999 on text and images, 0.9998 on a 30 s audio window.
/// Audio past 30 s is dropped, as in the reference.
///
/// One thread at a time; `close()` frees the model (about 1 GB, or 0.25 GB text-only).
public final class LlamaEmbedder: Embedder {
    public static let budgets = [70, 140, 280, 560, 1120]

    /// Which vectors this pipeline makes (the model files, llama.cpp, the resizing here, the prompts). It changes only
    /// when the vectors do, and `ReferenceVectorTests` says when that is: every llama.cpp update must reproduce the
    /// reference vectors, or come with a new version here (then every index embeds again). Indexes record this, not the
    /// llama.cpp build, so an update that leaves the vectors alone keeps them (b11461 made version 1).
    public static let vectorVersion = 1

    /// The llama.cpp release this was built with (`scripts/build-llama.sh`), for logs.
    public static let buildTag = LLAMA_BUILD_TAG

    /// What every LlamaEmbedder reports (its `vectorSource` goes into index fingerprints), known without loading it.
    public static let modelInfo = WorkerInfo(model: "google/embeddinggemma-2", revision: LlamaModels.revision,
                                             runtime: "llama.cpp-vectors\(vectorVersion)",
                                             dtype: "text-q8_0+mmproj-q8_0", dim: 768, textOnly: false,
                                             loadSeconds: nil)

    public private(set) var info: WorkerInfo
    private var model: OpaquePointer?
    private var context: OpaquePointer?
    private var media: OpaquePointer?
    private var batch: OpaquePointer?
    private var vocab: OpaquePointer?
    private var embeddingSize: Int = 768   // 768: the output projection
    private var rowSize: Int = 0           // the width of encoder rows fed to the text model
    private let maxTokens: Int
    private static let maxSequences = 16
    private var sequences: Int32 = 0  // in `batch`
    private var tokens = 0            // in `batch`
    private var position: llama_pos = 0
    private var closed = false
    private var consecutiveEncoderFailures = 0

    /// `textOnly`: just the text model (queries). `log`: where llama.cpp's warnings and errors go (stderr when nil).
    public init(models: LlamaModels, textOnly: Bool, log: URL? = nil) throws {
        let started = ProcessInfo.processInfo.systemUptime
        // One input must fit one micro-batch: 2048 tokens (the reference's cut), which also holds a 1120-token image or
        // a 750-token 30 s clip. Queries are short, so the query encoder reserves less and cuts at 512.
        let maxTokens = textOnly ? 512 : 2048
        self.maxTokens = maxTokens
        let known = Self.modelInfo
        self.info = WorkerInfo(model: known.model, revision: known.revision, runtime: known.runtime, dtype: known.dtype,
                               dim: known.dim, textOnly: textOnly, loadSeconds: nil)

        guard textOnly || models.media != nil else {
            throw WorkerError.notFound("\(LlamaModels.mediaFile) (images and audio) isn't downloaded yet")
        }

        LlamaLog.shared.send(to: log)
        LlamaLog.shared.retain()
        var keepLog = false
        defer {
            if !keepLog {
                freeHandles()
                closed = true
                LlamaLog.shared.release()
            }
        }

        let initialCPU = Self.cpuOnly
        let forcedGPU = Self.forcedDevice == "gpu"
        Self.ensureBackend(cpuOnly: initialCPU)
        #if os(macOS)
        let canFallbackToCPU = !initialCPU && !forcedGPU && Self.hasLoadedGPUDevice()
        let attempts = canFallbackToCPU ? [false, true] : [initialCPU]
        #else
        let primaryGPU = initialCPU ? nil : Self.primaryVulkanGPUDevice()
        if !initialCPU && primaryGPU == nil && forcedGPU {
            throw WorkerError.notFound(
                "no NVIDIA or AMD Vulkan GPU available (Intel GPUs use OpenVINO; use DIGUP_DEVICE=intel-gpu)"
            )
        }
        let attempts: [Bool]
        if initialCPU || primaryGPU == nil {
            attempts = [true]
        } else if forcedGPU {
            attempts = [false]
        } else {
            attempts = [false, true]
        }
        #endif

        var ranOnCPU = initialCPU
        var lastError: Error?
        for (attemptIndex, useCPU) in attempts.enumerated() {
            do {
                try loadRuntime(models: models, textOnly: textOnly, useCPU: useCPU)
                // The first calls build the Metal/Vulkan pipelines: pay that now (the panel is opening).
                // CPU has no GPU shaders to compile, so skip redundant warmup runs.
                if !useCPU {
                    for _ in 0..<2 { _ = try embedTexts([Prompts.query("warm up")]) }
                }
                ranOnCPU = useCPU
                lastError = nil
                break
            } catch {
                freeHandles()
                lastError = error
                let hasNext = attemptIndex + 1 < attempts.count
                if !useCPU && hasNext {
                    LlamaLog.shared.line("GPU initialization failed (\(error)); falling back to CPU")
                    continue
                }
                throw error
            }
        }
        if let lastError {
            throw lastError
        }

        keepLog = true
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - started)
        let seconds = (elapsed * 100).rounded() / 100
        info = WorkerInfo(model: info.model, revision: info.revision, runtime: info.runtime, dtype: info.dtype,
                          dim: info.dim, textOnly: textOnly, loadSeconds: seconds)
        LlamaLog.shared.line("ready in \(seconds) s (\(textOnly ? "text-only" : "full"), "
                             + "\(ranOnCPU ? "cpu" : "gpu"), llama.cpp \(Self.buildTag), vectors \(Self.vectorVersion))")
    }

    private func loadRuntime(models: LlamaModels, textOnly: Bool, useCPU: Bool) throws {
        var modelParams = llama_model_default_params()
        #if os(macOS)
        modelParams.n_gpu_layers = useCPU ? 0 : 999
        guard let model = llama_model_load_from_file(models.text.path, modelParams) else {
            throw WorkerError.failed("can't load \(models.text.path)")
        }
        #else
        let selectedGPU: ggml_backend_dev_t?
        let model: OpaquePointer
        if useCPU {
            selectedGPU = nil
            modelParams.n_gpu_layers = 0
            modelParams.split_mode = LLAMA_SPLIT_MODE_NONE
            modelParams.main_gpu = -1
            guard let loaded = llama_model_load_from_file(models.text.path, modelParams) else {
                throw WorkerError.failed("can't load \(models.text.path)")
            }
            model = loaded
        } else {
            guard let primaryGPU = Self.primaryVulkanGPUDevice() else {
                throw WorkerError.notFound(
                    "no NVIDIA or AMD Vulkan GPU available (Intel GPUs use OpenVINO; use DIGUP_DEVICE=intel-gpu)"
                )
            }
            selectedGPU = primaryGPU
            modelParams.n_gpu_layers = 999
            modelParams.split_mode = LLAMA_SPLIT_MODE_NONE
            modelParams.main_gpu = 0
            var devList: [ggml_backend_dev_t?] = [primaryGPU, nil]
            guard let loaded = devList.withUnsafeMutableBufferPointer({ buffer -> OpaquePointer? in
                modelParams.devices = buffer.baseAddress
                return llama_model_load_from_file(models.text.path, modelParams)
            }) else {
                throw WorkerError.failed("can't load \(models.text.path)")
            }
            model = loaded
        }
        #endif
        var params = llama_context_default_params()
        params.n_ctx = UInt32(maxTokens)
        params.n_batch = UInt32(maxTokens)
        params.n_ubatch = UInt32(maxTokens)
        params.n_seq_max = UInt32(Self.maxSequences)
        params.kv_unified = true   // each input may use the whole context, as in llama-embedding
        params.embeddings = true
        params.pooling_type = LLAMA_POOLING_TYPE_MEAN
        #if !os(macOS)
        params.n_threads = Self.threads
        params.n_threads_batch = Self.threads
        #endif
        guard let context = llama_init_from_model(model, params) else {
            llama_model_free(model)
            throw WorkerError.failed("can't create a llama.cpp context")
        }
        var media: OpaquePointer?
        if let mediaFile = models.media, !textOnly {
            var mediaParams = mtmd_context_params_default()
            mediaParams.use_gpu = !useCPU
            mediaParams.print_timings = false
            mediaParams.warmup = !useCPU
            mediaParams.image_min_tokens = 1      // never rescale: images arrive at their final size (ImageSizing)
            mediaParams.image_max_tokens = 1120
            #if !os(macOS)
            mediaParams.n_threads = Self.threads
            mediaParams.device = useCPU ? nil : selectedGPU
            #endif
            media = mtmd_init_from_file(mediaFile.path, model, mediaParams)
            if media == nil {
                llama_free(context)
                llama_model_free(model)
                throw WorkerError.failed("can't load \(mediaFile.path)")
            }
        }
        guard let batch = llama_batch_ext_init(context) else {
            if let media { mtmd_free(media) }
            llama_free(context)
            llama_model_free(model)
            throw WorkerError.failed("can't allocate a llama.cpp batch")
        }
        guard let vocab = llama_model_get_vocab(model) else {
            llama_batch_ext_free(batch)
            if let media { mtmd_free(media) }
            llama_free(context)
            llama_model_free(model)
            throw WorkerError.failed("can't read llama.cpp model vocabulary")
        }

        self.model = model
        self.context = context
        self.media = media
        self.batch = batch
        self.vocab = vocab
        embeddingSize = Int(llama_model_n_embd_out(model))
        rowSize = Int(llama_model_n_embd_inp(model))
        let known = Self.modelInfo
        info = WorkerInfo(model: known.model, revision: known.revision, runtime: known.runtime, dtype: known.dtype,
                          dim: embeddingSize, textOnly: textOnly, loadSeconds: nil)
    }

    private func freeHandles() {
        if let batch { llama_batch_ext_free(batch) }
        if let media { mtmd_free(media) }
        if let context { llama_free(context) }
        if let model { llama_model_free(model) }
        (batch, media, context, model, vocab) = (nil, nil, nil, nil, nil)
        sequences = 0
        tokens = 0
        position = 0
    }

    deinit { close() }

    public func close() {
        freeHandles()
        if !closed {
            closed = true
            LlamaLog.shared.release()
        }
    }

    private func requireOpen() throws -> (context: OpaquePointer, batch: OpaquePointer, vocab: OpaquePointer) {
        guard let context, let batch, let vocab else {
            throw WorkerError.failed("embedder is closed")
        }
        return (context, batch, vocab)
    }

    // MARK: Embedder

    public func embedTexts(_ texts: [String]) throws -> [[Float]] {
        _ = try requireOpen()
        guard !texts.isEmpty else { return [] }
        reset()
        defer { reset() }
        var vectors: [[Float]] = []
        for text in texts {
            let tokens = try tokenize(text)
            if sequences > 0 && (sequences == Self.maxSequences || self.tokens + tokens.count > maxTokens) {
                vectors += try run()
            }
            begin()
            for token in tokens { try add(token: token) }
        }
        if sequences > 0 { vectors += try run() }
        return vectors
    }

    public func embedImages(_ paths: [String], budget: Int) throws -> [Embedding] {
        _ = try requireOpen()
        guard media != nil else { throw WorkerError.failed("this embedder was started text-only") }
        guard Self.budgets.contains(budget) else { throw WorkerError.failed("budget must be one of \(Self.budgets)") }
        return try embedMediaBatch(paths, image: true, budget: budget)
    }

    public func embedAudio(_ paths: [String]) throws -> [Embedding] {
        _ = try requireOpen()
        guard media != nil else { throw WorkerError.failed("this embedder was started text-only") }
        return try embedMediaBatch(paths, image: false, budget: 0)
    }

    /// One file's vector, or why it has none (an unreadable file must not sink its neighbours, while fatal
    /// engine/GPU `WorkerError`s propagate so indexing pauses cleanly instead of marking files failed).
    private func embedding(_ make: () throws -> [Float]) throws -> Embedding {
        do {
            return Embedding(vector: try make(), error: nil)
        } catch let error as WorkerError {
            throw error
        } catch {
            return Embedding(vector: nil, error: String("\(error)".prefix(300)))
        }
    }

    // MARK: Media

    private enum MediaPiece {
        case tokens([llama_token])
        case embeddings([Float], count: Int)
    }

    private struct PreparedMedia {
        let pieces: [MediaPiece]
        let totalTokens: Int
    }

    /// Encodes media items and batches their text-backbone sequences into shared `llama_process` calls up to
    /// `maxSequences` / `maxTokens`, isolating per-file decode/encode errors while propagating fatal `WorkerError`s.
    private func embedMediaBatch(_ paths: [String], image: Bool, budget: Int) throws -> [Embedding] {
        guard !paths.isEmpty else { return [] }
        if paths.count == 1 {
            return [try embedding { try embedSingleMedia(paths[0], image: image, budget: budget) }]
        }

        var results = [Embedding](repeating: Embedding(vector: nil, error: nil), count: paths.count)
        var queuedIndices: [Int] = []
        reset()
        defer { reset() }

        func flushBatch() throws {
            guard !queuedIndices.isEmpty else { return }
            let vectors = try run()
            guard vectors.count == queuedIndices.count else {
                throw WorkerError.failed("batch returned \(vectors.count) vectors for \(queuedIndices.count) inputs")
            }
            for (index, vector) in zip(queuedIndices, vectors) {
                results[index] = Embedding(vector: vector, error: nil)
            }
            queuedIndices.removeAll(keepingCapacity: true)
        }

        for (index, path) in paths.enumerated() {
            let prepared: PreparedMedia
            do {
                prepared = try prepareMedia(path, image: image, budget: budget)
            } catch let error as WorkerError {
                throw error
            } catch {
                results[index] = Embedding(vector: nil, error: String("\(error)".prefix(300)))
                continue
            }

            if prepared.totalTokens == 0 || prepared.totalTokens > maxTokens {
                results[index] = Embedding(vector: nil, error: "media token count out of range (\(prepared.totalTokens))")
                continue
            }
            if !queuedIndices.isEmpty && (sequences == Self.maxSequences || self.tokens + prepared.totalTokens > maxTokens) {
                try flushBatch()
            }

            do {
                begin()
                for piece in prepared.pieces {
                    switch piece {
                    case .tokens(let tokenList):
                        for token in tokenList { try add(token: token) }
                    case .embeddings(var rows, let count):
                        try rows.withUnsafeMutableBufferPointer { buffer in
                            guard let base = buffer.baseAddress else { return }
                            try add(rows: base, count: count)
                        }
                    }
                }
                queuedIndices.append(index)
            } catch let error as WorkerError {
                throw error
            } catch {
                // Should not happen given pre-checked token/sequence caps; fail loudly to avoid partial-sequence corruption.
                throw WorkerError.failed("failed to queue \(path): \(error)")
            }
        }
        try flushBatch()
        return results
    }

    private func recordEncoderFailure(path: String) throws -> Never {
        consecutiveEncoderFailures += 1
        if consecutiveEncoderFailures >= 3 {
            throw WorkerError.failed("the media encoder failed \(consecutiveEncoderFailures) times in a row (last: \(path))")
        }
        throw LlamaError("the encoder failed on \(path)")
    }

    private func embedSingleMedia(_ path: String, image: Bool, budget: Int) throws -> [Float] {
        guard let media else { throw WorkerError.failed("this embedder was started text-only") }
        let bitmap = try load(path, image: image, budget: budget)
        defer { mtmd_bitmap_free(bitmap) }
        guard let chunks = mtmd_input_chunks_init() else {
            throw WorkerError.failed("can't allocate mtmd input chunks")
        }
        defer { mtmd_input_chunks_free(chunks) }
        var bitmaps: [OpaquePointer?] = [bitmap]
        let status = String(cString: mtmd_default_marker()).withCString { marker in
            var text = mtmd_input_text(text: marker, text_len: strlen(marker), add_special: true, parse_special: true)
            return mtmd_tokenize(media, chunks, &text, &bitmaps, 1)
        }
        guard status == 0 else { throw LlamaError("can't tokenize \(path) (\(status))") }

        let chunkCount = mtmd_input_chunks_size(chunks)
        var totalTokens = 0
        for index in 0..<chunkCount {
            let chunk = mtmd_input_chunks_get(chunks, index)
            if mtmd_input_chunk_get_type(chunk) == MTMD_INPUT_CHUNK_TYPE_TEXT {
                var count = 0
                if mtmd_input_chunk_get_tokens_text(chunk, &count) != nil, count > 0 {
                    totalTokens += count
                }
            } else {
                totalTokens += mtmd_input_chunk_get_n_tokens(chunk)
            }
        }
        guard totalTokens > 0, totalTokens <= maxTokens else {
            throw LlamaError("media token count out of range (\(totalTokens)): \(path)")
        }

        reset()
        defer { reset() }
        begin()
        for index in 0..<chunkCount {
            let chunk = mtmd_input_chunks_get(chunks, index)
            if mtmd_input_chunk_get_type(chunk) == MTMD_INPUT_CHUNK_TYPE_TEXT {
                var count = 0
                guard let tokens = mtmd_input_chunk_get_tokens_text(chunk, &count), count > 0 else { continue }
                for i in 0..<count { try add(token: tokens[i]) }
            } else {
                guard mtmd_encode_chunk(media, chunk) == 0, let rows = mtmd_get_output_embd(media) else {
                    try recordEncoderFailure(path: path)
                }
                consecutiveEncoderFailures = 0
                let count = mtmd_input_chunk_get_n_tokens(chunk)
                guard count > 0 else { continue }
                try add(rows: rows, count: count)
            }
        }
        return try run()[0]
    }

    private func prepareMedia(_ path: String, image: Bool, budget: Int) throws -> PreparedMedia {
        guard let media else { throw WorkerError.failed("this embedder was started text-only") }
        let bitmap = try load(path, image: image, budget: budget)
        defer { mtmd_bitmap_free(bitmap) }
        guard let chunks = mtmd_input_chunks_init() else {
            throw WorkerError.failed("can't allocate mtmd input chunks")
        }
        defer { mtmd_input_chunks_free(chunks) }
        var bitmaps: [OpaquePointer?] = [bitmap]
        let status = String(cString: mtmd_default_marker()).withCString { marker in
            var text = mtmd_input_text(text: marker, text_len: strlen(marker), add_special: true, parse_special: true)
            return mtmd_tokenize(media, chunks, &text, &bitmaps, 1)
        }
        guard status == 0 else { throw LlamaError("can't tokenize \(path) (\(status))") }

        var pieces: [MediaPiece] = []
        var totalTokens = 0
        for index in 0..<mtmd_input_chunks_size(chunks) {
            let chunk = mtmd_input_chunks_get(chunks, index)
            if mtmd_input_chunk_get_type(chunk) == MTMD_INPUT_CHUNK_TYPE_TEXT {
                var count = 0
                guard let tokens = mtmd_input_chunk_get_tokens_text(chunk, &count), count > 0 else { continue }
                pieces.append(.tokens(Array(UnsafeBufferPointer(start: tokens, count: count))))
                totalTokens += count
            } else {
                guard mtmd_encode_chunk(media, chunk) == 0, let rows = mtmd_get_output_embd(media) else {
                    try recordEncoderFailure(path: path)
                }
                consecutiveEncoderFailures = 0
                let count = mtmd_input_chunk_get_n_tokens(chunk)
                guard count > 0 else { continue }
                let copied = Array(UnsafeBufferPointer(start: rows, count: count * rowSize))
                pieces.append(.embeddings(copied, count: count))
                totalTokens += count
            }
        }
        return PreparedMedia(pieces: pieces, totalTokens: totalTokens)
    }

    /// Reads an image or audio file with mtmd's helpers (stb_image, miniaudio at 16 kHz), resizes images for `budget`
    /// and cuts audio at 30 s. The caller frees the bitmap.
    private func load(_ path: String, image: Bool, budget: Int) throws -> OpaquePointer {
        #if os(Windows)
        // mtmd opens a path with fopen, which on Windows reads it in the ANSI code page (a temp folder under a Bengali
        // user name wouldn't open), so the bytes go in instead: its file variant reads them into a buffer the same way.
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        guard !bytes.isEmpty else { throw LlamaError("empty file: \(path)") }
        let wrapper = bytes.withUnsafeBytes { buffer in
            mtmd_helper_bitmap_init_from_buf(media, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, false,
                                             mtmd_helper_init_opt_default())
        }
        #else
        let wrapper = mtmd_helper_bitmap_init_from_file(media, path, false, mtmd_helper_init_opt_default())
        #endif
        if let video = wrapper.video_ctx {
            if let bitmap = wrapper.bitmap { mtmd_bitmap_free(bitmap) }
            mtmd_helper_video_free(video)
            throw LlamaError("video goes in as frames and sound, not as a file: \(path)")
        }
        guard let bitmap = wrapper.bitmap else { throw LlamaError("can't read \(path)") }
        guard mtmd_bitmap_is_audio(bitmap) != image else {
            mtmd_bitmap_free(bitmap)
            throw LlamaError("not \(image ? "an image" : "audio"): \(path)")
        }
        if image {
            let width = Int(mtmd_bitmap_get_nx(bitmap)), height = Int(mtmd_bitmap_get_ny(bitmap))
            guard let target = ImageSizing.targetSize(height: height, width: width, budget: budget) else {
                mtmd_bitmap_free(bitmap)
                throw LlamaError("image too thin to embed: \(path)")
            }
            guard target != (height, width) else { return bitmap }
            defer { mtmd_bitmap_free(bitmap) }
            let pixels = ImageSizing.resizeBicubic(mtmd_bitmap_get_data(bitmap), width: width, height: height,
                                                   toWidth: target.width, toHeight: target.height)
            guard let resized = mtmd_bitmap_init(UInt32(target.width), UInt32(target.height), pixels) else {
                throw LlamaError("can't resize \(path)")
            }
            return resized
        }
        let samples = mtmd_bitmap_get_n_bytes(bitmap) / MemoryLayout<Float>.size
        let sampleRate = Int(mtmd_get_audio_sample_rate(media))
        guard sampleRate > 0 else {
            mtmd_bitmap_free(bitmap)
            throw WorkerError.failed("invalid audio sample rate (\(sampleRate))")
        }
        let limit = 30 * sampleRate
        guard samples > limit else { return bitmap }
        defer { mtmd_bitmap_free(bitmap) }
        let prefix = mtmd_bitmap_get_data(bitmap).withMemoryRebound(to: Float.self, capacity: limit) {
            mtmd_bitmap_init_from_audio(limit, $0)
        }
        guard let prefix else { throw LlamaError("can't cut \(path) at 30 s") }
        return prefix
    }

    // MARK: Text model

    /// `<bos> text <eos>`, cut to `maxTokens` the way transformers cuts (keeping both special tokens).
    private func tokenize(_ text: String) throws -> [llama_token] {
        guard let vocab else { throw WorkerError.failed("embedder is closed") }
        let byteCount = text.utf8.count
        guard byteCount <= Int(Int32.max) else {
            throw WorkerError.failed("input text too long to tokenize (\(byteCount) bytes)")
        }
        var tokens = [llama_token](repeating: 0, count: min(byteCount + 9, maxTokens + 8))
        // `parse_special: false` prevents literal `<bos>`, `<eos>`, `<|image|>`, or `<|audio|>` in documents/code
        // from injecting control/media tokens (`add_special: true` already frames `<bos> ... <eos>`).
        var count = text.withCString { cstr in
            llama_tokenize(vocab, cstr, Int32(byteCount), &tokens, Int32(tokens.count), true, false)
        }
        if count == Int32.min {
            throw WorkerError.failed("input text exceeds llama_tokenize token limit")
        }
        if count < 0 {
            let needed = -Int(count)
            tokens = [llama_token](repeating: 0, count: needed)
            count = text.withCString { cstr in
                llama_tokenize(vocab, cstr, Int32(byteCount), &tokens, Int32(tokens.count), true, false)
            }
            if count == Int32.min || count < 0 {
                throw WorkerError.failed("llama_tokenize failed (\(count))")
            }
        }
        tokens.removeLast(tokens.count - Int(count))
        if tokens.count > maxTokens {
            tokens = Array(tokens[0..<(maxTokens - 1)]) + [llama_vocab_eos(vocab)]
        }
        guard !tokens.isEmpty else {
            let bos = llama_vocab_bos(vocab)
            let eos = llama_vocab_eos(vocab)
            if bos >= 0 && eos >= 0 { return [bos, eos] }
            if bos >= 0 { return [bos] }
            return [0]
        }
        return tokens
    }

    /// Starts the next input in the batch (each input is its own sequence).
    private func begin() {
        sequences += 1
        position = 0
    }

    /// Drops everything added so far, including an input that failed halfway.
    private func reset() {
        if let batch { llama_batch_ext_clear(batch) }
        sequences = 0
        tokens = 0
        position = 0
    }

    private func add(token: llama_token) throws {
        guard let batch else { throw WorkerError.failed("embedder is closed") }
        try place(llama_batch_ext_add_token(batch, sequences - 1, token))
    }

    private func add(rows: UnsafeMutablePointer<Float>, count: Int) throws {
        guard let batch else { throw WorkerError.failed("embedder is closed") }
        for row in 0..<count {
            let embd = llama_embd(data: rows + row * rowSize, n_rows: 1, n_embd: rowSize)   // copied by the batch
            try place(llama_batch_ext_add_embd(batch, sequences - 1, embd))
        }
    }

    private func place(_ index: Int32) throws {
        guard let batch else { throw WorkerError.failed("embedder is closed") }
        guard index >= 0 else { throw LlamaError("batch full (\(index))") }
        var pos: [llama_pos] = [position, 0, 0, 0]
        guard llama_batch_ext_set_pos(batch, index, &pos), llama_batch_ext_set_output_embd(batch, index, true) else {
            throw LlamaError("can't place token \(index)")
        }
        position += 1
        tokens += 1
    }

    /// Runs the text model over the batch and returns one L2-normalized vector per input, in order.
    private func run() throws -> [[Float]] {
        let (context, batch, _) = try requireOpen()
        defer { reset() }
        let status = llama_process(context, LLAMA_PROCESS_TYPE_ENCODE, batch)
        guard status == 0 else { throw WorkerError.failed("llama_process failed (\(status))") }
        let dim = embeddingSize
        var output: [[Float]] = []
        output.reserveCapacity(Int(sequences))
        for sequence in 0..<sequences {
            guard let pooled = llama_get_embeddings_seq(context, sequence) else {
                throw WorkerError.failed("no pooled embedding for input \(sequence)")
            }
            var sum = 0.0
            for i in 0..<dim {
                let value = Double(pooled[i])
                guard value.isFinite else {
                    throw WorkerError.failed("non-finite embedding from llama.cpp for input \(sequence)")
                }
                sum += value * value
            }
            guard sum.isFinite, sum > 0 else {
                throw WorkerError.failed("zero or overflow embedding from llama.cpp for input \(sequence)")
            }
            let scale = Float(1 / sum.squareRoot())
            guard scale.isFinite else {
                throw WorkerError.failed("non-finite normalization scale for input \(sequence)")
            }
            var nonFinite = false
            let vector = [Float](unsafeUninitializedCapacity: dim) { buffer, initializedCount in
                for i in 0..<dim {
                    let normalized = pooled[i] * scale
                    if !normalized.isFinite {
                        nonFinite = true
                        initializedCount = i
                        return
                    }
                    buffer[i] = normalized
                }
                initializedCount = dim
            }
            if nonFinite {
                throw WorkerError.failed("non-finite normalized embedding for input \(sequence)")
            }
            output.append(vector)
        }
        return output
    }

    private static var forcedDevice: String? {
        IntelNPUBootstrap.envValue("DIGUP_DEVICE")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    /// The GPU left out: where this machine's speed check found its processor faster than its GPU
    /// (`MeasuredCosts.Speed.device`; the helpers set it before the model loads), or `DIGUP_DEVICE=cpu`.
    nonisolated(unsafe) public static var cpuOnly = forcedDevice == "cpu"

    public typealias VulkanGPUInfo = DigUpKit.VulkanGPUInfo

    /// A GPU llama.cpp can run on here (Metal on a Mac; NVIDIA or AMD via Vulkan elsewhere, with Intel GPUs
    /// excluded so they route to OpenVINO), before `cpuOnly` leaves it out.
    public static var hasGPU: Bool {
        ensureBackend(cpuOnly: false)
        return backendLock.withLock { gpuFound }
    }

    /// Eligible NVIDIA or AMD Vulkan GPUs detected on Linux/Windows (sorted discrete-first by VRAM). Empty on macOS.
    public static var vulkanGPUs: [VulkanGPUInfo] {
        #if os(macOS)
        return []
        #else
        ensureBackend(cpuOnly: false)
        return backendLock.withLock { cachedVulkanGPUs }
        #endif
    }

    /// Intel GPUs reported by Vulkan that were excluded so they route through OpenVINO instead. Empty on macOS.
    public static var skippedIntelVulkanGPUs: [String] {
        #if os(macOS)
        return []
        #else
        ensureBackend(cpuOnly: false)
        return backendLock.withLock { cachedSkippedIntelVulkanGPUs }
        #endif
    }

    private static let backendLock = NSLock()
    nonisolated(unsafe) private static var logInstalled = false
    nonisolated(unsafe) private static var llamaInitialized = false
    nonisolated(unsafe) private static var cpuBackendLoaded = false
    nonisolated(unsafe) private static var allBackendsLoaded = false
    nonisolated(unsafe) private static var gpuFound = false
    #if !os(macOS)
    nonisolated(unsafe) private static var cachedVulkanGPUs: [VulkanGPUInfo] = []
    nonisolated(unsafe) private static var cachedSkippedIntelVulkanGPUs: [String] = []
    nonisolated(unsafe) private static var cachedPrimaryVulkanDevice: ggml_backend_dev_t? = nil
    #endif

    private static func isGPU(_ device: ggml_backend_dev_t?) -> Bool {
        let type = ggml_backend_dev_type(device)
        return type == GGML_BACKEND_DEVICE_TYPE_GPU || type == GGML_BACKEND_DEVICE_TYPE_IGPU
    }

    private static func hasLoadedGPUDevice() -> Bool {
        (0..<ggml_backend_dev_count()).contains { isGPU(ggml_backend_dev_get($0)) }
    }

    /// Process-wide ggml/llama.cpp backend setup. When `cpuOnly == true` on Linux/Windows, loads ONLY the best
    /// CPU backend module so Vulkan DLLs and drivers are never touched.
    private static func ensureBackend(cpuOnly: Bool) {
        backendLock.withLock {
            if !logInstalled {
                llama_log_set(LlamaLog.callback, LlamaLog.userData)
                mtmd_helper_log_set(LlamaLog.callback, LlamaLog.userData)
                logInstalled = true
            }
            #if os(macOS)
            if !llamaInitialized {
                llama_backend_init()
                llamaInitialized = true
                gpuFound = hasLoadedGPUDevice()   // Metal
            }
            #else
            if cpuOnly {
                if !cpuBackendLoaded && !allBackendsLoaded {
                    loadCPUBackendOnly()
                    if ggml_backend_dev_count() == 0 {
                        loadAllBackends()
                        unloadGPUBackends()
                        allBackendsLoaded = false
                    }
                    cpuBackendLoaded = true
                    logLoadedBackends(note: "cpu-only")
                }
            } else if !allBackendsLoaded {
                if !cpuBackendLoaded {
                    loadCPUBackendOnly()
                    cpuBackendLoaded = true
                }
                loadGPUBackendsOnly()
                if ggml_backend_dev_count() == 0 {
                    loadAllBackends()
                    unloadNonVulkanGPUBackends()
                }
                refreshVulkanInventoryLocked()
                allBackendsLoaded = true
                logLoadedBackends(note: nil)
            }
            if !llamaInitialized {
                llama_backend_init()
                llamaInitialized = true
            }
            #endif
        }
    }

    #if !os(macOS)
    private static func primaryVulkanGPUDevice() -> ggml_backend_dev_t? {
        ensureBackend(cpuOnly: false)
        return backendLock.withLock { cachedPrimaryVulkanDevice }
    }

    private static func refreshVulkanInventoryLocked() {
        let devCount = ggml_backend_dev_count()
        var descriptors: [VulkanDeviceFilter.DeviceDescriptor] = []
        var handles: [ggml_backend_dev_t] = []
        descriptors.reserveCapacity(devCount)
        handles.reserveCapacity(devCount)

        for i in 0..<devCount {
            guard let dev = ggml_backend_dev_get(i) else { continue }
            let backendName: String
            if let reg = ggml_backend_dev_backend_reg(dev), let cName = ggml_backend_reg_name(reg) {
                backendName = String(cString: cName)
            } else {
                backendName = ""
            }
            var props = ggml_backend_dev_props()
            ggml_backend_dev_get_props(dev, &props)
            let name = props.name.map { String(cString: $0) } ?? ""
            let description = props.description.map { String(cString: $0) } ?? ""
            let pciBusID = props.device_id.map { String(cString: $0) }
            let isGPU = props.type == GGML_BACKEND_DEVICE_TYPE_GPU || props.type == GGML_BACKEND_DEVICE_TYPE_IGPU
            let isDiscrete = props.type == GGML_BACKEND_DEVICE_TYPE_GPU
            descriptors.append(VulkanDeviceFilter.DeviceDescriptor(
                backendName: backendName,
                name: name,
                description: description,
                pciBusID: pciBusID,
                isGPU: isGPU,
                isDiscrete: isDiscrete,
                memoryBytes: UInt64(props.memory_total)
            ))
            handles.append(dev)
        }

        let selection = VulkanDeviceFilter.select(
            from: descriptors,
            lookupPCIVendor: VulkanDeviceFilter.makeSystemPCIVendorLookup()
        )
        cachedVulkanGPUs = selection.eligible
        cachedSkippedIntelVulkanGPUs = selection.skippedIntel
        cachedPrimaryVulkanDevice = selection.eligibleIndices.first.map { handles[$0] }
        gpuFound = !selection.eligible.isEmpty
    }

    /// The threads llama.cpp computes on (what runs on the CPU: all of it on a machine without a GPU): every logical
    /// processor up to 8, where llama.cpp's default is 4; `DIGUP_THREADS` says otherwise. 43 photos, 2026-10-12: an
    /// i5-8350U laptop (4 cores, 8 threads) 227 s on 4 threads, 174 s on 8; a Core Ultra 9 285K (8 + 16
    /// cores) 48 s on 4, 31 s on 8, 29–30 s on 12, 40 s on 24 (its slow cores hold the others back).
    static let threads: Int32 = {
        let chosen = IntelNPUBootstrap.envValue("DIGUP_THREADS")
            .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return max(1, chosen ?? Int32(min(ProcessInfo.processInfo.activeProcessorCount, 8)))
    }()

    private static func backendFolders() -> [String] {
        var folders: [String] = []
        if let chosen = IntelNPUBootstrap.envValue("DIGUP_BACKENDS")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !chosen.isEmpty {
            folders.append(chosen)
        }
        if let executable = Bundle.main.executableURL {
            folders.append(executable.deletingLastPathComponent().path)
        }
        let vendorLib = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Vendor/llama/lib").path
        if FileManager.default.fileExists(atPath: vendorLib) {
            folders.append(vendorLib)
        }
        folders.append(FileManager.default.currentDirectoryPath)
        return folders
    }

    private static func probeCPUBackendScore(_ path: String) -> Int32? {
        typealias ScoreFn = @convention(c) () -> Int32
        #if os(Windows)
        var native = path.replacingOccurrences(of: "/", with: "\\")
        if native.count >= 3, native.first == "\\",
           native[native.index(native.startIndex, offsetBy: 2)] == ":" {
            native.removeFirst()
        }
        guard let handle = native.withCString(encodedAs: UTF16.self, { LoadLibraryW($0) }) else { return nil }
        defer { _ = FreeLibrary(handle) }
        guard let sym = GetProcAddress(handle, "ggml_backend_score") else { return 0 }
        return unsafeBitCast(sym, to: ScoreFn.self)()
        #elseif canImport(Glibc) || canImport(Musl)
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else { return nil }
        defer { _ = dlclose(handle) }
        guard let sym = dlsym(handle, "ggml_backend_score") else { return 0 }
        return unsafeBitCast(sym, to: ScoreFn.self)()
        #else
        return nil
        #endif
    }

    private static func isBaselineCPUVariant(_ loweredName: String) -> Bool {
        loweredName.contains("-x64") || loweredName.contains("-sse42") || loweredName.contains("-arm")
    }

    /// Loads only the best CPU variant module (`[lib]ggml-cpu-*.[so|dll]`) without touching Vulkan DLLs.
    private static func loadCPUBackendOnly() {
        #if os(Windows)
        let prefix = "ggml-cpu-"
        let ext = ".dll"
        let baseName = "ggml-cpu.dll"
        #else
        let prefix = "libggml-cpu-"
        let ext = ".so"
        let baseName = "libggml-cpu.so"
        #endif
        let fm = FileManager.default
        for folder in backendFolders() {
            guard let entries = try? fm.contentsOfDirectory(atPath: folder) else { continue }
            var bestScore: Int32 = 0
            var bestPath: String?
            var bestFallbackPath: String?
            var fallbackIsBaseline = false
            for entry in entries.sorted() {
                let lowered = entry.lowercased()
                guard lowered.hasPrefix(prefix), lowered.hasSuffix(ext) else { continue }
                let fullPath = URL(fileURLWithPath: folder).appendingPathComponent(entry).path
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: fullPath, isDirectory: &isDir), !isDir.boolValue else { continue }
                guard let score = probeCPUBackendScore(fullPath) else { continue }
                if score > bestScore {
                    bestScore = score
                    bestPath = fullPath
                } else if score == 0 {
                    let baseline = isBaselineCPUVariant(lowered)
                    if bestFallbackPath == nil || (baseline && !fallbackIsBaseline) {
                        bestFallbackPath = fullPath
                        fallbackIsBaseline = baseline
                    }
                }
            }
            if let bestPath {
                _ = ggml_backend_load(bestPath)
                if ggml_backend_dev_count() > 0 { return }
            }
            let basePath = URL(fileURLWithPath: folder).appendingPathComponent(baseName).path
            if fm.fileExists(atPath: basePath) {
                _ = ggml_backend_load(basePath)
                if ggml_backend_dev_count() > 0 { return }
            }
            if let bestFallbackPath {
                _ = ggml_backend_load(bestFallbackPath)
                if ggml_backend_dev_count() > 0 { return }
            }
        }
    }

    /// Loads ONLY the Vulkan GPU backend module (`ggml-vulkan.dll` / `libggml-vulkan.so`).
    private static func loadGPUBackendsOnly() {
        #if os(Windows)
        let names = ["ggml-vulkan.dll"]
        #else
        let names = ["libggml-vulkan.so"]
        #endif
        let fm = FileManager.default
        for folder in backendFolders() {
            var loadedAny = false
            for name in names {
                let path = URL(fileURLWithPath: folder).appendingPathComponent(name).path
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
                    if ggml_backend_load(path) != nil { loadedAny = true }
                }
            }
            if loadedAny { return }
        }
    }

    private static func loadAllBackends() {
        for folder in backendFolders() where ggml_backend_dev_count() == 0 {
            ggml_backend_load_all_from_path(folder)
        }
        if ggml_backend_dev_count() == 0 { ggml_backend_load_all() }
    }

    private static func unloadGPUBackends() {
        for index in (0..<ggml_backend_reg_count()).reversed() {
            let registry = ggml_backend_reg_get(index)
            if (0..<ggml_backend_reg_dev_count(registry)).contains(where: { isGPU(ggml_backend_reg_dev_get(registry, $0)) }) {
                ggml_backend_unload(registry)
            }
        }
    }

    private static func unloadNonVulkanGPUBackends() {
        for index in (0..<ggml_backend_reg_count()).reversed() {
            let registry = ggml_backend_reg_get(index)
            let regName = ggml_backend_reg_name(registry).map { String(cString: $0) } ?? ""
            if regName == "Vulkan" { continue }
            if (0..<ggml_backend_reg_dev_count(registry)).contains(where: { isGPU(ggml_backend_reg_dev_get(registry, $0)) }) {
                ggml_backend_unload(registry)
            }
        }
    }

    private static func logLoadedBackends(note: String?) {
        let names = (0..<ggml_backend_reg_count()).map {
            String(cString: ggml_backend_reg_name(ggml_backend_reg_get($0)))
        }.joined(separator: ", ")
        let suffix = note.map { " (\($0))" } ?? ""
        LlamaLog.shared.line("backends: \(names)\(suffix)")
        if !cachedVulkanGPUs.isEmpty {
            let list = cachedVulkanGPUs.map { gpu in
                "\(gpu.name) [\(gpu.vendor), \(gpu.isDiscrete ? "discrete" : "integrated"), \(gpu.memoryBytes / (1024 * 1024)) MiB]"
            }.joined(separator: "; ")
            LlamaLog.shared.line("vulkan gpus: \(list)")
        }
        if !cachedSkippedIntelVulkanGPUs.isEmpty {
            LlamaLog.shared.line("vulkan skipped intel gpus (routed to OpenVINO): \(cachedSkippedIntelVulkanGPUs.joined(separator: "; "))")
        }
    }
    #endif
}

/// A problem with one input (it gets no vector; its neighbours go on).
struct LlamaError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// llama.cpp's log is process-wide: warnings and errors go to one file (or stderr), the rest is dropped (it logs a lot
/// at load time).
final class LlamaLog: @unchecked Sendable {
    static let shared = LlamaLog()
    nonisolated(unsafe) static let userData = Unmanaged.passUnretained(shared).toOpaque()
    nonisolated(unsafe) static let callback: ggml_log_callback = { level, text, userData in
        guard let text, let userData else { return }
        Unmanaged<LlamaLog>.fromOpaque(userData).takeUnretainedValue().write(level, String(cString: text))
    }

    private let lock = NSLock()
    private var file: FileHandle?             // nil: stderr
    private var currentPath: String?
    private var activeUsers = 0
    private var level = GGML_LOG_LEVEL_INFO   // CONT continues the previous message, at its level

    func send(to url: URL?) {
        lock.withLock {
            // Never close or hijack an active log handle while another embedder is still using it.
            if activeUsers > 0 {
                if file != nil || url == nil { return }
            }
            if let url, file != nil, currentPath == url.path {
                return
            }
            try? file?.close()
            file = nil
            currentPath = nil
            guard let url else { return }
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value,
               size > 5 * 1024 * 1024 {
                let backup = URL(fileURLWithPath: url.path + ".old")
                try? fm.removeItem(at: backup)
                try? fm.moveItem(at: url, to: backup)
            }
            if !fm.fileExists(atPath: url.path) {
                _ = fm.createFile(atPath: url.path, contents: nil)
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                file = handle
                currentPath = url.path
            }
        }
    }

    func retain() {
        lock.withLock { activeUsers += 1 }
    }

    func release() {
        lock.withLock {
            activeUsers = max(0, activeUsers - 1)
            if activeUsers == 0 {
                try? file?.close()
                file = nil
                currentPath = nil
            }
        }
    }

    /// One of our own lines.
    func line(_ message: String) {
        lock.withLock {
            try? (file ?? .standardError).write(contentsOf: Data("[llama.cpp worker] \(message)\n".utf8))
        }
    }

    private func write(_ level: ggml_log_level, _ text: String) {
        lock.withLock {
            if level != GGML_LOG_LEVEL_CONT { self.level = level }
            guard self.level.rawValue >= GGML_LOG_LEVEL_WARN.rawValue else { return }
            try? (file ?? .standardError).write(contentsOf: Data(text.utf8))
        }
    }
}
