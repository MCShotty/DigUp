import Foundation
#if os(Windows)
import WinSDK
#elseif canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// What the embedding runtime reports about its model; part of the index fingerprint.
public struct WorkerInfo: Codable, Sendable {
    public let model: String
    public let revision: String
    public let runtime: String
    public let dtype: String
    public let dim: Int
    public let textOnly: Bool
    public let loadSeconds: Double?

    public init(model: String, revision: String, runtime: String, dtype: String, dim: Int, textOnly: Bool,
                loadSeconds: Double?) {
        self.model = model
        self.revision = revision
        self.runtime = runtime
        self.dtype = dtype
        self.dim = dim
        self.textOnly = textOnly
        self.loadSeconds = loadSeconds
    }

    /// Vectors from different models, revisions, runtimes or precisions must never share an index.
    public var vectorSource: String { "\(model)@\(revision.prefix(7)) \(runtime) \(dtype)" }
}

/// The four calls every embedding runtime answers: the model linked into this process (llama.cpp, `LlamaRuntime`), or
/// a worker process speaking JSON lines (`EmbeddingWorker`: the mlx-vlm reference, Intel NPU OpenVINO, or `digup worker`).
/// One thread at a time.
public protocol Embedder: AnyObject {
    var info: WorkerInfo { get }
    func embedTexts(_ texts: [String]) throws -> [[Float]]
    func embedImages(_ paths: [String], budget: Int) throws -> [Embedding]
    func embedAudio(_ paths: [String]) throws -> [Embedding]
    /// Frees the model. Safe to call twice.
    func close()
}

/// How to start a worker process that speaks the JSON-lines protocol (see `EmbeddingWorker`).
public struct WorkerConfig: Sendable {
    public var executable: URL
    public var arguments: [String]
    public var environment: [String: String] = [:]
    public var log: URL?
    /// The worker process's priority: user-initiated for the query encoder (App Nap and efficiency cores can slow
    /// a search from 125 to 650 ms), utility for background indexing.
    public var qos: QualityOfService = .default
    /// Maximum time to wait for a single RPC reply before declaring the worker wedged.
    /// Also acts as the default for `startupTimeout` unless `startupTimeout` is explicitly set.
    public var readTimeout: TimeInterval = 300
    /// Maximum time to wait for initial worker startup (`{"ready": true}`), e.g. cold NPU blob compilation.
    /// Defaults to `nil` (uses `readTimeout`, which defaults to 300s).
    public var startupTimeout: TimeInterval? = nil
    /// Alias for `readTimeout` when configuring RPC timeout separately from `startupTimeout`.
    public var rpcTimeout: TimeInterval {
        get { readTimeout }
        set { readTimeout = newValue }
    }

    public init(executable: URL, arguments: [String]) {
        self.executable = executable
        self.arguments = arguments
    }

    /// The bundled helper (`digup worker`): EmbeddingGemma 2 on llama.cpp, what the app ships with.
    public static func helper(_ executable: URL) -> WorkerConfig {
        WorkerConfig(executable: executable, arguments: ["worker"])
    }

    /// The Python mlx-vlm worker in `folder` (the repo's `worker/`): the reference runtime for evals.
    public static func python(_ folder: URL,
                              environment: [String: String] = ProcessInfo.processInfo.environment) throws -> WorkerConfig {
        #if os(Windows)
        let python = folder.appendingPathComponent(".venv/Scripts/python.exe")
        #else
        let python = folder.appendingPathComponent(".venv/bin/python")
        #endif
        guard IntelNPU.isExecutableRegularFile(atPath: python.path) else {
            throw WorkerError.notFound("worker environment missing; run: uv sync --project \(folder.path)")
        }
        let model = "google/embeddinggemma-2"
        var config = WorkerConfig(executable: python, arguments: [
            "-I", "-u", folder.appendingPathComponent("digup_worker.py").path, "--model", model,
        ])
        config.environment["TOKENIZERS_PARALLELISM"] = "false"
        // Once the model is on disk, nothing should touch the network.
        if EmbeddingWorker.modelIsCached(model, environment: environment) {
            config.environment["HF_HUB_OFFLINE"] = "1"
        }
        return config
    }

    /// The native OpenVINO Intel NPU/GPU Python worker in `folder` (`worker/intel-npu` or bundled `npu-worker`).
    public static func intelNPU(_ folder: URL, model: URL, cacheDir: URL? = nil,
                                device: String? = nil) throws -> WorkerConfig {
        if IntelNPU.samePath(folder, IntelNPU.installedWorkerDirectory),
           IntelNPU.scriptSyncNeeded(in: folder) {
            try? IntelNPUBootstrap.syncWorkerScriptLocked(into: folder)
        }
        guard let python = IntelNPU.pythonExecutable(in: folder) else {
            throw WorkerError.notFound("Intel NPU worker Python environment missing in \(folder.path)")
        }
        let script = folder.appendingPathComponent("digup_npu_worker.py")
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw WorkerError.notFound("Intel NPU worker script missing: \(script.path)")
        }
        // `-u` forces unbuffered stdio because `-I` (isolated mode) ignores `PYTHONUNBUFFERED=1`.
        var arguments = ["-I", "-u", script.path, "--model", model.path]
        if let cacheDir {
            arguments += ["--cache-dir", cacheDir.path]
        }
        if let rawDevice = device?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDevice.isEmpty {
            arguments += ["--device", rawDevice]
        }
        return WorkerConfig(executable: python, arguments: arguments)
    }

    /// Backwards-compatible overload ignoring legacy `dispatchLibDir`.
    public static func intelNPU(_ folder: URL, model: URL, cacheDir: URL? = nil,
                                dispatchLibDir: String?) throws -> WorkerConfig {
        try intelNPU(folder, model: model, cacheDir: cacheDir, device: nil)
    }

    /// $DIGUP_WORKER_DIR: a worker folder to use instead of the built-in runtime (mlx-vlm for evals: `worker`).
    public static func fromEnvironment(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> WorkerConfig? {
        guard let raw = IntelNPUBootstrap.envValue("DIGUP_WORKER_DIR", in: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return try python(URL(fileURLWithPath: raw), environment: environment)
    }
}

public enum WorkerError: Error, CustomStringConvertible {
    case notFound(String), failed(String), died(String)

    public var description: String {
        switch self {
        case .notFound(let why): "worker not found: \(why)"
        case .failed(let why): "worker error: \(why)"
        case .died(let why): "worker stopped: \(why)"
        }
    }
}

/// One embedding (or why the file couldn't be embedded).
public struct Embedding: Sendable {
    public let vector: [Float]?
    public let error: String?

    public init(vector: [Float]?, error: String?) {
        self.vector = vector
        self.error = error
    }
}

/// Talks to a worker process over stdin/stdout, one JSON line each way (the protocol is in
/// `worker/digup_worker.py` and `worker/intel-npu/digup_npu_worker.py`). The model lives in that separate process
/// so its memory goes back to the OS when it exits.
public final class EmbeddingWorker: Embedder {
    public private(set) var info = WorkerInfo(model: "", revision: "", runtime: "", dtype: "", dim: Vectors.dimension,
                                              textOnly: false, loadSeconds: nil)   // until the worker reports in
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let channel = PipeChannel()
    private var buffer = Data()
    private var nextID = 1
    private let log: URL?
    private let startupTimeout: TimeInterval
    private let rpcTimeout: TimeInterval
    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()
    private let closeLock = NSLock()
    private var closed = false
    private var started = false
    private var activeProcess: ActiveProcess?

    private static let activeLock = NSLock()
    nonisolated(unsafe) private static var activeWorkers: [ObjectIdentifier: ActiveProcess] = [:]
    private static let ignoreSIGPIPE: Void = {
        #if !os(Windows)
        _ = signal(SIGPIPE, SIG_IGN)
        #endif
    }()

    private struct Request: Encodable {
        let id: Int
        let op: String
        let inputs: [String]?
        let budget: Int?
    }

    private struct Reply: Decodable {
        let id: Int?
        let ok: Bool?
        let ready: Bool?
        let error: String?
        let dim: Int?
        let vectors: String?
        let errors: [String?]?
        let info: WorkerInfo?
    }

    public init(_ config: WorkerConfig, textOnly: Bool) throws {
        _ = Self.ignoreSIGPIPE
        process.executableURL = config.executable
        process.qualityOfService = config.qos
        process.arguments = config.arguments + (textOnly ? ["--text-only"] : [])
        // Strip Linux AppImage `$APPDIR` `LD_LIBRARY_PATH`/`PYTHONPATH` for external workers (e.g. Python/OpenVINO),
        // while preserving them if `digup` spawns itself (`WorkerConfig.helper`).
        let isSelfHelper = Bundle.main.executableURL.map { IntelNPU.samePath(config.executable, $0) } ?? false
        let baseEnv = isSelfHelper
            ? ProcessInfo.processInfo.environment
            : IntelNPU.sanitizedSubprocessEnvironment(ProcessInfo.processInfo.environment)
        process.environment = baseEnv.merging(config.environment) { $1 }
        process.standardInput = input
        process.standardOutput = output
        log = config.log
        rpcTimeout = max(0.1, config.readTimeout)
        startupTimeout = max(0.1, config.startupTimeout ?? config.readTimeout)

        var stderrHandle: FileHandle?
        if let log = config.log {
            do {
                try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
                Self.rotateLogIfNeeded(log)
                if !FileManager.default.fileExists(atPath: log.path) {
                    _ = FileManager.default.createFile(atPath: log.path, contents: nil)
                }
                let handle = try FileHandle(forWritingTo: log)
                _ = try? handle.seekToEnd()
                stderrHandle = handle
                process.standardError = handle
            } catch {
                // Fall back to nullDevice if the log file is locked (e.g., Windows sharing violation) or unwritable.
                process.standardError = FileHandle.nullDevice
            }
        } else {
            process.standardError = FileHandle.nullDevice
        }

        do {
            try process.run()
        } catch {
            try? stderrHandle?.close()
            try? input.fileHandleForReading.close()
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            throw error
        }
        // Close parent's copy of the stderr log handle right after launch (the child inherited its own).
        try? stderrHandle?.close()
        stderrHandle = nil
        started = true

        let tracked = ActiveProcess(pid: process.processIdentifier)
        activeProcess = tracked
        Self.register(tracked)

        let outReader = IntelNPU.SendableBox(output.fileHandleForReading)
        let pipeChannel = channel
        Thread.detachNewThread {
            defer {
                try? outReader.value.close()
                pipeChannel.finish()
            }
            #if os(Windows)
            // On Windows swift-corelibs-foundation, `FileHandle.read(upToCount: N)` calls `_readDataOfLength(N, untilEOF: true)`
            // which loops `ReadFile` until all N bytes arrive or EOF — deadlocking on incremental JSON-line replies (< 64 KiB).
            // `availableData` passes `untilEOF: false` (one `ReadFile`, returns immediately on any data and returns empty Data on
            // `ERROR_BROKEN_PIPE`). This thread solely owns `outReader` and only closes it after exiting the loop.
            while true {
                let chunk = outReader.value.availableData
                if chunk.isEmpty { break }
                pipeChannel.append(chunk)
            }
            #else
            let fd = outReader.value.fileDescriptor
            var raw = [UInt8](repeating: 0, count: 65_536)
            while true {
                let n = raw.withUnsafeMutableBytes { buf -> Int in
                    guard let base = buf.baseAddress else { return 0 }
                    return read(fd, base, buf.count)
                }
                if n > 0 {
                    pipeChannel.append(Data(raw[..<n]))
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            #endif
        }

        do {
            let ready = try readReply(timeout: startupTimeout)
            guard ready.ready == true, let info = ready.info else {
                throw WorkerError.failed(ready.error ?? "didn't start\(logTail())")
            }
            self.info = info
        } catch {
            close(force: true)
            throw error
        }
    }

    deinit { close(force: false) }

    /// PIDs of all currently live tracked `EmbeddingWorker` child processes (e.g. for Watchdog memory accounting).
    public static func activeProcessIDs() -> [Int32] {
        let live = activeLock.withLock { Array(activeWorkers.values) }
        return live.compactMap { $0.livePID }
    }

    /// Terminates all currently live `EmbeddingWorker` child processes cleanly without racing Foundation `Process`
    /// methods across threads (Job Object / `TerminateProcess` on Windows; `pid` + descendants on POSIX).
    /// Safe to call from `Watchdog.stop()` or `ParentWatch`.
    public static func terminateActive() {
        let live = activeLock.withLock { Array(activeWorkers.values) }
        guard !live.isEmpty else { return }

        #if os(Windows)
        for worker in live {
            worker.terminateNow()
        }
        #else
        for worker in live {
            worker.signalTerm()
        }
        let termDeadline = ProcessInfo.processInfo.systemUptime + 0.5
        while ProcessInfo.processInfo.systemUptime < termDeadline, live.contains(where: { $0.isAlive }) {
            Thread.sleep(forTimeInterval: 0.02)
        }
        for worker in live where worker.isAlive {
            worker.signalKill()
        }
        let killDeadline = ProcessInfo.processInfo.systemUptime + 0.5
        while ProcessInfo.processInfo.systemUptime < killDeadline, live.contains(where: { $0.isAlive }) {
            Thread.sleep(forTimeInterval: 0.02)
        }
        #endif
    }

    /// Sends a lightweight `{"op":"info"}` health-check RPC and returns the worker's reported `WorkerInfo`.
    public func ping() throws -> WorkerInfo {
        if closeLock.withLock({ closed }) {
            throw WorkerError.died("worker is closed")
        }
        let id = nextID
        nextID += 1
        let line = try jsonEncoder.encode(Request(id: id, op: "info", inputs: nil, budget: nil))
        do {
            try input.fileHandleForWriting.write(contentsOf: line + [0x0A])
        } catch {
            close(force: true)
            throw WorkerError.died("can't write to the worker\(logTail())")
        }
        let reply = try readReply(timeout: rpcTimeout)
        guard reply.id == id else {
            close(force: true)
            throw WorkerError.failed("reply out of order")
        }
        guard reply.ok == true, let reported = reply.info else {
            throw WorkerError.failed(reply.error ?? "worker health check failed")
        }
        return reported
    }

    public func embedTexts(_ texts: [String]) throws -> [[Float]] {
        guard !texts.isEmpty else { return [] }
        let results = try send("text", texts, budget: nil)
        return try results.map { item in
            if let error = item.error {
                throw WorkerError.failed(error)
            }
            guard let vector = item.vector, vector.count == Vectors.dimension else {
                throw WorkerError.failed("missing text embedding")
            }
            return vector
        }
    }

    public func embedImages(_ paths: [String], budget: Int) throws -> [Embedding] {
        guard !paths.isEmpty else { return [] }
        return try send("image", paths, budget: budget)
    }

    public func embedAudio(_ paths: [String]) throws -> [Embedding] {
        guard !paths.isEmpty else { return [] }
        return try send("audio", paths, budget: nil)
    }

    public func close() {
        close(force: false)
    }

    public func close(force: Bool) {
        let shouldClose = closeLock.withLock { () -> Bool in
            if closed { return false }
            closed = true
            return true
        }
        guard shouldClose else { return }

        if started {
            if !force && process.isRunning {
                if let line = try? jsonEncoder.encode(Request(id: 0, op: "quit", inputs: nil, budget: nil)) {
                    try? input.fileHandleForWriting.write(contentsOf: line + [0x0A])
                }
            }
            try? input.fileHandleForWriting.close()

            if !force && process.isRunning {
                let deadline = ProcessInfo.processInfo.systemUptime + 3.0
                while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
            }

            if process.isRunning {
                activeProcess?.terminateNow()
                if process.isRunning {
                    let waitLimit = force ? 0.2 : 1.0
                    let termDeadline = ProcessInfo.processInfo.systemUptime + waitLimit
                    while process.isRunning, ProcessInfo.processInfo.systemUptime < termDeadline {
                        Thread.sleep(forTimeInterval: 0.02)
                    }
                }
                #if !os(Windows)
                if process.isRunning {
                    activeProcess?.signalKill()
                }
                #endif
            }
            process.waitUntilExit()
            activeProcess?.markExited()
            // Child is reaped so stdout EOF arrives promptly and the reader thread closes `output.fileHandleForReading`.
            channel.waitUntilFinished(timeout: 1.0)
        } else {
            try? input.fileHandleForReading.close()
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
        }

        if let tracked = activeProcess {
            tracked.markExited()
            tracked.closeJob()
            Self.unregister(tracked)
            activeProcess = nil
        }
        buffer = Data()
    }

    private func send(_ op: String, _ inputs: [String], budget: Int?) throws -> [Embedding] {
        if closeLock.withLock({ closed }) {
            throw WorkerError.died("worker is closed")
        }
        let id = nextID
        nextID += 1
        let line = try jsonEncoder.encode(Request(id: id, op: op, inputs: inputs, budget: budget))
        do {
            try input.fileHandleForWriting.write(contentsOf: line + [0x0A])
        } catch {
            close(force: true)
            throw WorkerError.died("can't write to the worker\(logTail())")
        }
        let reply = try readReply(timeout: rpcTimeout)
        guard reply.id == id else {
            close(force: true)
            throw WorkerError.failed("reply out of order")
        }
        guard reply.ok == true, let encoded = reply.vectors, let data = Data(base64Encoded: encoded) else {
            throw WorkerError.failed(reply.error ?? "no vectors")
        }
        let dim = reply.dim ?? Vectors.dimension
        guard dim == Vectors.dimension else {
            throw WorkerError.failed("unexpected vector dimension \(dim) (expected \(Vectors.dimension))")
        }
        if let errors = reply.errors, errors.count != inputs.count {
            throw WorkerError.failed("worker returned \(errors.count) error entries for \(inputs.count) inputs")
        }
        let expectedFloats = dim * inputs.count
        let expectedBytes = expectedFloats * MemoryLayout<Float>.size
        guard data.count == expectedBytes else {
            throw WorkerError.failed("got \(data.count) vector bytes (expected \(expectedBytes) for \(inputs.count) × \(dim))")
        }
        let errors = reply.errors
        let strideBytes = dim * MemoryLayout<Float>.size
        return try data.withUnsafeBytes { rawBytes -> [Embedding] in
            var results: [Embedding] = []
            results.reserveCapacity(inputs.count)
            for index in inputs.indices {
                if let err = errors?[index] {
                    results.append(Embedding(vector: nil, error: err))
                    continue
                }
                let baseOffset = index * strideBytes
                var sumSq = 0.0
                var invalidValue = false
                let vector = [Float](unsafeUninitializedCapacity: dim) { buffer, initializedCount in
                    for i in 0..<dim {
                        let value = rawBytes.loadUnaligned(fromByteOffset: baseOffset + i * 4, as: Float.self)
                        if !value.isFinite || !Float16(value).isFinite {
                            invalidValue = true
                            initializedCount = i
                            return
                        }
                        let d = Double(value)
                        sumSq += d * d
                        buffer[i] = value
                    }
                    initializedCount = dim
                }
                if invalidValue {
                    throw WorkerError.failed("worker returned non-finite embedding values")
                }
                guard sumSq.isFinite && sumSq > 1e-12 else {
                    throw WorkerError.failed("worker returned zero-norm embedding vector")
                }
                results.append(Embedding(vector: vector, error: nil))
            }
            return results
        }
    }

    private func readReply(timeout: TimeInterval) throws -> Reply {
        let deadlineUptime = ProcessInfo.processInfo.systemUptime + timeout
        var scanOffset = 0
        while true {
            let searchStart = buffer.index(buffer.startIndex, offsetBy: scanOffset)
            if let newline = buffer[searchStart...].firstIndex(of: 0x0A) {
                var line = buffer[buffer.startIndex..<newline]
                let afterNewline = buffer.index(after: newline)
                if afterNewline == buffer.endIndex {
                    buffer = Data()
                } else {
                    buffer.removeSubrange(buffer.startIndex..<afterNewline)
                }
                scanOffset = 0
                while line.last == 0x0D { line = line.dropLast() }
                guard !line.isEmpty else { continue }
                do {
                    return try jsonDecoder.decode(Reply.self, from: line)
                } catch {
                    let preview = String(decoding: line.prefix(200), as: UTF8.self)
                    close(force: true)
                    throw WorkerError.failed("invalid reply from worker (\(preview)): \(error.localizedDescription)\(logTail())")
                }
            }
            scanOffset = buffer.count
            switch channel.read(untilUptime: deadlineUptime) {
            case .data(let chunk):
                buffer.append(chunk)
            case .eof:
                let waitDeadline = ProcessInfo.processInfo.systemUptime + 0.2
                while process.isRunning, ProcessInfo.processInfo.systemUptime < waitDeadline {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                let exitDetail = process.isRunning
                    ? "closed stdout unexpectedly"
                    : "exited (status \(process.terminationStatus))"
                close(force: true)
                throw WorkerError.died("\(exitDetail)\(logTail())")
            case .timedOut:
                close(force: true)
                throw WorkerError.failed("timed out after \(Int(timeout.rounded()))s waiting for worker reply\(logTail())")
            }
        }
    }

    private func logTail() -> String {
        Self.tailOfLog(log)
    }

    /// Reads at most the last 32 KiB of `log` with lossy UTF-8 decoding (safe on multi-GB logs or non-UTF-8 bytes).
    static func tailOfLog(_ log: URL?, maxBytes: Int = 32 * 1024) -> String {
        guard let log, let handle = try? FileHandle(forReadingFrom: log) else { return "" }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        let limit = UInt64(max(1, maxBytes))
        let start = fileSize > limit ? fileSize - limit : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.read(upToCount: max(1, maxBytes)), !data.isEmpty else { return "" }
        let text = String(decoding: data, as: UTF8.self)
        var tail = text.split(whereSeparator: \.isNewline).suffix(6).joined(separator: "\n  ")
        if tail.count > 600 {
            tail = "…" + String(tail.suffix(600))
        }
        return tail.isEmpty ? "" : "; worker log (\(log.path)):\n  \(tail)"
    }

    private static func rotateLogIfNeeded(_ log: URL, maxBytes: Int64 = 5 * 1024 * 1024) {
        let fm = FileManager.default
        guard let size = (try? fm.attributesOfItem(atPath: log.path)[.size] as? NSNumber)?.int64Value,
              size > maxBytes else { return }
        let backup = URL(fileURLWithPath: log.path + ".old")
        try? fm.removeItem(at: backup)
        try? fm.moveItem(at: log, to: backup)
    }

    static func modelIsCached(_ model: String,
                              environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let fm = FileManager.default
        if fm.fileExists(atPath: model) { return true }
        let folder = "models--" + model.replacingOccurrences(of: "/", with: "--")
        let snapshots = ModelFiles.huggingFaceHub(environment: environment)
            .appendingPathComponent(folder)
            .appendingPathComponent("snapshots")
        guard let entries = try? fm.contentsOfDirectory(atPath: snapshots.path) else { return false }
        return entries.contains { entry in
            guard !entry.hasPrefix(".") else { return false }
            let snapshotDir = snapshots.appendingPathComponent(entry)
            guard let files = try? fm.contentsOfDirectory(atPath: snapshotDir.path) else { return false }
            return !files.isEmpty
        }
    }

    private static func register(_ active: ActiveProcess) {
        activeLock.withLock { activeWorkers[ObjectIdentifier(active)] = active }
    }

    private static func unregister(_ active: ActiveProcess) {
        _ = activeLock.withLock { activeWorkers.removeValue(forKey: ObjectIdentifier(active)) }
    }

    private final class ActiveProcess: @unchecked Sendable {
        let pid: Int32
        private let job: IntelNPU.ProcessJob
        private let stateLock = NSLock()
        private var exited = false

        init(pid: Int32) {
            self.pid = pid
            self.job = IntelNPU.ProcessJob(pid: pid)
        }

        var livePID: Int32? {
            stateLock.withLock { (!exited && pid > 0) ? pid : nil }
        }

        var isAlive: Bool {
            guard let pid = livePID else { return false }
            #if os(Windows)
            return true
            #else
            return kill(pid, 0) == 0
            #endif
        }

        func markExited() {
            stateLock.withLock { exited = true }
        }

        func terminateNow() {
            let shouldSignal = stateLock.withLock { !exited && pid > 0 }
            guard shouldSignal else { return }
            job.terminate()
        }

        #if !os(Windows)
        func signalTerm() {
            let shouldSignal = stateLock.withLock { !exited && pid > 0 }
            guard shouldSignal else { return }
            let descendants = IntelNPU.descendantPIDs(of: pid)
            for child in descendants { _ = kill(child, SIGTERM) }
            let isOwnGroup = getpgid(pid) == pid
            _ = kill(isOwnGroup ? -pid : pid, SIGTERM)
        }

        func signalKill() {
            let shouldSignal = stateLock.withLock { !exited && pid > 0 }
            guard shouldSignal else { return }
            let descendants = IntelNPU.descendantPIDs(of: pid)
            for child in descendants { _ = kill(child, SIGKILL) }
            let isOwnGroup = getpgid(pid) == pid
            _ = kill(isOwnGroup ? -pid : pid, SIGKILL)
        }
        #endif

        func closeJob() {
            job.close()
        }
    }

    private final class PipeChannel: @unchecked Sendable {
        enum ReadResult {
            case data(Data)
            case eof
            case timedOut
        }

        private let condition = NSCondition()
        private var chunks: [Data] = []
        private var finished = false

        func append(_ data: Data) {
            condition.lock()
            chunks.append(data)
            condition.signal()
            condition.unlock()
        }

        func finish() {
            condition.lock()
            finished = true
            condition.broadcast()
            condition.unlock()
        }

        func read(untilUptime deadlineUptime: TimeInterval) -> ReadResult {
            condition.lock()
            defer { condition.unlock() }
            while chunks.isEmpty && !finished {
                let remaining = deadlineUptime - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 { return .timedOut }
                _ = condition.wait(until: Date(timeIntervalSinceNow: min(remaining, 1.0)))
            }
            if !chunks.isEmpty {
                if chunks.count == 1 {
                    return .data(chunks.removeFirst())
                }
                var combined = Data()
                combined.reserveCapacity(chunks.reduce(0) { $0 + $1.count })
                for chunk in chunks { combined.append(chunk) }
                chunks.removeAll()
                return .data(combined)
            }
            return .eof
        }

        func waitUntilFinished(timeout: TimeInterval) {
            let deadlineUptime = ProcessInfo.processInfo.systemUptime + timeout
            condition.lock()
            defer { condition.unlock() }
            while !finished {
                let remaining = deadlineUptime - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 { break }
                _ = condition.wait(until: Date(timeIntervalSinceNow: min(remaining, 0.25)))
            }
        }
    }
}
