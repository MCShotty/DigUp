import DigUpKit
import Foundation
import LlamaRuntime
#if os(Windows)
#if canImport(ucrt)
import ucrt
#endif
import WinSDK
#elseif canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Isolates a command's JSON stdout protocol from native library chatter (Vulkan/Mesa/CUDA/llama.cpp) by duplicating
/// stdout to a private handle and redirecting fd 1 → fd 2 before loading backends.
enum ProtocolOutput {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var isolated = false
    #if os(Windows)
    nonisolated(unsafe) private static var savedStdoutHandle: HANDLE?
    #else
    nonisolated(unsafe) private static var savedStdoutFD: Int32 = -1
    nonisolated(unsafe) private static var savedHandle: FileHandle?
    #endif

    /// Duplicates stdout to a private channel and points standard output to standard error (idempotent).
    static func isolate() {
        lock.withLock {
            guard !isolated else { return }
            isolated = true
            fflush(nil)
            #if os(Windows)
            guard let currentOut = GetStdHandle(STD_OUTPUT_HANDLE),
                  currentOut != INVALID_HANDLE_VALUE,
                  let currentErr = GetStdHandle(STD_ERROR_HANDLE),
                  currentErr != INVALID_HANDLE_VALUE else {
                return
            }
            var duplicated: HANDLE?
            let ok = DuplicateHandle(
                GetCurrentProcess(),
                currentOut,
                GetCurrentProcess(),
                &duplicated,
                0,
                false,
                DWORD(DUPLICATE_SAME_ACCESS)
            )
            if ok, let duplicated {
                savedStdoutHandle = duplicated
                // Redirect both CRT fd 1 (`stdout`/C `printf`/DLLs) and Win32 `STD_OUTPUT_HANDLE` to stderr.
                _ = _dup2(2, 1)
                _ = SetStdHandle(STD_OUTPUT_HANDLE, currentErr)
            }
            #else
            let dupFD = fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, 0)
            if dupFD >= 0 {
                _ = dup2(STDERR_FILENO, STDOUT_FILENO)
                savedStdoutFD = dupFD
                savedHandle = FileHandle(fileDescriptor: dupFD, closeOnDealloc: false)
            }
            #endif
        }
    }

    static func writeData(_ data: Data) {
        lock.withLock {
            #if os(Windows)
            if let handle = savedStdoutHandle {
                data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var offset = 0
                    while offset < raw.count {
                        var written: DWORD = 0
                        let chunk = DWORD(min(raw.count - offset, Int(DWORD.max)))
                        if !WriteFile(handle, base.advanced(by: offset), chunk, &written, nil) || written == 0 {
                            break
                        }
                        offset += Int(written)
                    }
                }
                return
            }
            try? FileHandle.standardOutput.write(contentsOf: data)
            #else
            if let handle = savedHandle {
                try? handle.write(contentsOf: data)
            } else {
                try? FileHandle.standardOutput.write(contentsOf: data)
            }
            #endif
        }
    }

    /// Serializes a JSON line and writes it to the isolated protocol stdout (and mirrors `event == "error"` to stderr).
    static func writeJSON(_ fields: [String: Any], pretty: Bool = false) {
        var errLine: Data?
        if fields["event"] as? String == "error", let message = fields["message"] as? String {
            let fatal = (fields["fatal"] as? Bool) == true ? " (fatal)" : ""
            errLine = Data("error\(fatal): \(message)\n".utf8)
        }
        let options: JSONSerialization.WritingOptions = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        let jsonLine = (try? JSONSerialization.data(withJSONObject: fields, options: options)).map { $0 + [0x0A] }
        if let errLine { try? FileHandle.standardError.write(contentsOf: errLine) }
        if let jsonLine { writeData(jsonLine) }
    }

    static func writeJSONObject(_ object: Any, pretty: Bool = false) {
        let options: JSONSerialization.WritingOptions = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: options) else { return }
        writeData(data + [0x0A])
    }

    /// Lock-free emergency output for `Watchdog.stop()` so a wedged thread holding `ProtocolOutput.lock`
    /// cannot block termination.
    static func writeUnblockedError(message: String) {
        let errBytes = Data("error: \(message)\n".utf8)
        let jsonBytes = (try? JSONSerialization.data(
            withJSONObject: ["event": "error", "message": message],
            options: [.sortedKeys]
        )).map { $0 + [0x0A] }
        #if os(Windows)
        if let errHandle = GetStdHandle(STD_ERROR_HANDLE), errHandle != INVALID_HANDLE_VALUE {
            errBytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written: DWORD = 0
                _ = WriteFile(errHandle, base, DWORD(raw.count), &written, nil)
            }
        }
        if let jsonBytes, let outHandle = savedStdoutHandle ?? GetStdHandle(STD_OUTPUT_HANDLE),
           outHandle != INVALID_HANDLE_VALUE {
            jsonBytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written: DWORD = 0
                _ = WriteFile(outHandle, base, DWORD(raw.count), &written, nil)
            }
        }
        #else
        errBytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = write(STDERR_FILENO, base, raw.count)
        }
        if let jsonBytes {
            let fd = savedStdoutFD >= 0 ? savedStdoutFD : STDOUT_FILENO
            jsonBytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                _ = write(fd, base, raw.count)
            }
        }
        #endif
    }
}

/// `digup worker [--text-only]`: EmbeddingGemma 2 on llama.cpp as a process, speaking the JSON-lines protocol of
/// `worker/digup_worker.py` (see `EmbeddingWorker`). The app runs one as its query encoder, so the model's memory
/// goes back to the system when it exits. llama.cpp's warnings go to stderr.
func workerService(_ args: Arguments) -> Int32 {
    ProtocolOutput.isolate()
    let embedder: any Embedder
    do {
        // Pass `log: nil` so llama.cpp writes to stderr, which `EmbeddingWorker` already redirects to `worker.log`
        // (avoids dual-open log collisions and Windows sharing violations).
        embedder = try makeEmbedder(textOnly: args.flags.contains("--text-only"), log: nil, cacheFolder: args.indexFolder)
    } catch {
        ProtocolOutput.writeJSON(["ready": false, "error": "\(error)"])
        return 1
    }
    let info = embedder.info
    let infoFields: [String: Any] = [
        "model": info.model, "revision": info.revision, "runtime": info.runtime, "dtype": info.dtype, "dim": info.dim,
        "text_only": info.textOnly, "load_seconds": info.loadSeconds ?? 0,
    ]
    ProtocolOutput.writeJSON(["ready": true, "info": infoFields])
    while let line = readLine() {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { continue }
        guard let data = trimmed.data(using: .utf8),
              let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            ProtocolOutput.writeJSON(["id": NSNull(), "ok": false, "error": "bad json"])
            continue
        }
        let id: Any = request["id"] ?? NSNull()
        do {
            let embeddings: [Embedding]
            let op = request["op"] as? String
            switch op {
            case "quit":
                ProtocolOutput.writeJSON(["id": id, "ok": true])
                embedder.close()
                return 0
            case "info":
                ProtocolOutput.writeJSON(["id": id, "ok": true, "info": infoFields])
                continue
            case "text":
                guard let inputs = request["inputs"] as? [String] else {
                    throw CLIError("inputs must be an array of strings")
                }
                embeddings = try embedder.embedTexts(inputs).map { Embedding(vector: $0, error: nil) }
            case "image":
                guard let inputs = request["inputs"] as? [String] else {
                    throw CLIError("inputs must be an array of strings")
                }
                let budget: Int
                if let rawBudget = request["budget"] {
                    #if canImport(Darwin)
                    if let num = rawBudget as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
                        throw CLIError("budget must be a positive integer")
                    }
                    #endif
                    guard !(rawBudget is Bool), let b = rawBudget as? Int, b > 0 else {
                        throw CLIError("budget must be a positive integer")
                    }
                    budget = b
                } else {
                    budget = 280
                }
                embeddings = try embedder.embedImages(inputs, budget: budget)
            case "audio":
                guard let inputs = request["inputs"] as? [String] else {
                    throw CLIError("inputs must be an array of strings")
                }
                embeddings = try embedder.embedAudio(inputs)
            default:
                throw CLIError("unknown op \(op ?? "(none)")")
            }
            // Float32 little-endian, one row per input; an input that failed stays zero-filled and carries an error.
            let dim = info.dim
            let rowBytes = dim * MemoryLayout<Float>.size
            var raw = Data(count: embeddings.count * rowBytes)
            raw.withUnsafeMutableBytes { dst in
                guard let base = dst.baseAddress else { return }
                for (index, item) in embeddings.enumerated() {
                    guard let vector = item.vector, vector.count == dim else { continue }
                    vector.withUnsafeBytes { src in
                        guard let srcBase = src.baseAddress else { return }
                        base.advanced(by: index * rowBytes).copyMemory(from: srcBase, byteCount: rowBytes)
                    }
                }
            }
            ProtocolOutput.writeJSON([
                "id": id,
                "ok": true,
                "dim": dim,
                "count": embeddings.count,
                "vectors": raw.base64EncodedString(),
                "errors": embeddings.map { $0.error.map { $0 as Any } ?? NSNull() },
            ])
        } catch {
            ProtocolOutput.writeJSON(["id": id, "ok": false, "error": String("\(error)".prefix(500))])
        }
    }
    embedder.close()
    return 0
}
