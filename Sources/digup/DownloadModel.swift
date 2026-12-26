import DigUpKit
import Foundation

/// `digup download-model [--to DIR]`: the model files into DIR (default: DigUp's own Models folder), for shells that
/// set DigUp up on first launch (the Mac app downloads them itself, with the same `FileFetcher`). A file already in the
/// Hugging Face cache is copied from there; anything else is downloaded, picking up where an earlier try stopped. Every
/// file is checked (size, SHA-256) before it gets its name, so a file there is a good one.
///
/// JSON lines on stdout:
///   {"event":"file","name":…,"bytes":n,"from":"cache|download"}             a file started
///   {"event":"progress","name":…,"bytes":n,"total":n,"all_bytes":n,"all_total":n}   at most 5 times a second
///   {"event":"waiting"}                                                     no network yet: it waits for one
///   {"event":"verifying","name":…}                                          the SHA-256 check (about a second)
///   {"event":"retry","message":…,"seconds":n}                               a failure it will try again after
///   {"event":"done","folder":…} | {"event":"error","message":…}             the end (exit 0 | 1)
func downloadModel(_ args: Arguments) -> Int32 {
    ProtocolOutput.isolate()
    do {
        return try runDownloadModel(args)
    } catch {
        ProtocolOutput.writeJSON(["event": "error", "message": "\(error)"])
        return 1
    }
}

private func shouldSwitchToCurlImmediately(_ message: String) -> Bool {
    let lowered = message.lowercased()
    return lowered.contains("http/2")
        || lowered.contains("stream")
        || lowered.contains("connection lost")
        || lowered.contains("-1005")
        || lowered.contains("-1200")
        || lowered.contains("-1202")
        || lowered.contains("ssl")
        || lowered.contains("tls")
        || lowered.contains("certificate")
        || lowered.contains("revocation")
        || lowered.contains("schannel")
}

private func runDownloadModel(_ args: Arguments) throws -> Int32 {
    let env = ProcessInfo.processInfo.environment
    let folder = args.values["--to"].map(Arguments.folderURL)
        ?? IntelNPUBootstrap.envValue("DIGUP_MODELS", in: env)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : Arguments.folderURL($0) }
        ?? ModelFiles.installed
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

    let forcedDevice = IntelNPUBootstrap.envValue("DIGUP_DEVICE", in: env)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
    let npuOnly = args.flags.contains("--npu-only")
    let explicitNPU = npuOnly || args.flags.contains("--npu") || forcedDevice == "npu"
    let detectedNPU = IntelNPU.detect(environment: env)
    let npuAccessError = detectedNPU == nil ? IntelNPU.accessError(environment: env) : nil
    let autoNPU = !args.flags.contains("--no-npu") && forcedDevice != "cpu" && forcedDevice != "gpu"
        && detectedNPU != nil

    var required: [ModelFiles.File] = npuOnly ? [] : ModelFiles.all
    if !args.flags.contains("--no-npu"), explicitNPU || autoNPU {
        if let npuAccessError, detectedNPU == nil {
            try? FileHandle.standardError.write(contentsOf: Data("intel npu skipped: \(npuAccessError)\n".utf8))
            if explicitNPU {
                ProtocolOutput.writeJSON(["event": "error", "message": "Intel NPU unavailable: \(npuAccessError)"])
                return 1
            }
            ProtocolOutput.writeJSON(["event": "npu_unavailable", "reason": npuAccessError])
        } else {
            do {
                let workerDir = try IntelNPUBootstrap.ensureReady(environment: env) { stage in
                    ProtocolOutput.writeJSON(["event": "npu_setup", "stage": stage])
                }
                ProtocolOutput.writeJSON(["event": "npu_setup", "stage": "probing"])
                let probe = IntelNPU.probe(workerDir: workerDir, environment: env)
                if probe.available || explicitNPU {
                    required.append(contentsOf: ModelFiles.IntelNPU.all)
                } else {
                    let reason = probe.error ?? "Intel NPU is not ready"
                    try? FileHandle.standardError.write(contentsOf: Data("intel npu skipped: \(reason)\n".utf8))
                    ProtocolOutput.writeJSON(["event": "npu_unavailable", "reason": reason])
                }
            } catch {
                if explicitNPU {
                    ProtocolOutput.writeJSON(["event": "error", "message": "Intel NPU setup failed: \(error)"])
                    return 1
                }
                try? FileHandle.standardError.write(contentsOf: Data("intel npu setup skipped: \(error)\n".utf8))
                ProtocolOutput.writeJSON(["event": "npu_unavailable", "reason": "\(error)"])
            }
        }
    } else if !args.flags.contains("--no-npu"), forcedDevice != "cpu", forcedDevice != "gpu", let npuAccessError {
        // Hardware is present on Linux but lacks /dev/accel R/W permission (`render` group).
        try? FileHandle.standardError.write(contentsOf: Data("intel npu skipped: \(npuAccessError)\n".utf8))
        ProtocolOutput.writeJSON(["event": "npu_unavailable", "reason": npuAccessError])
    }

    let totalBytes = required.reduce(Int64(0)) { $0 + $1.bytes }
    let missing = ModelFiles.missing(in: folder, files: required)
    var done = totalBytes - missing.reduce(0) { $0 + $1.bytes }
    // Hoist curl HTTP/1.1 fallback across all files so a TLS/HTTP2-resetting proxy doesn't stall every file twice.
    var useCurlFallback = false

    for file in missing {
        let final = folder.appendingPathComponent(file.name)
        try FileManager.default.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let cached = ModelFiles.cachedCopy(of: file, environment: env),
           (try? ModelFiles.sha256(of: cached)) == file.sha256 {
            ProtocolOutput.writeJSON(["event": "file", "name": file.name, "bytes": file.bytes, "from": "cache"])
            let partial = folder.appendingPathComponent(file.name + ".partial")
            try? FileManager.default.removeItem(at: partial)
            try FileManager.default.copyItem(at: cached, to: partial)
            try? FileManager.default.removeItem(at: final)
            try FileManager.default.moveItem(at: partial, to: final)
            done += file.bytes
            continue
        }
        ProtocolOutput.writeJSON(["event": "file", "name": file.name, "bytes": file.bytes, "from": "download"])
        var failures = 0
        var checksumFailures = 0
        var totalAttempts = 0
        var urlSessionFailures = 0
        let partialPath = folder.appendingPathComponent(file.name + ".partial")
        while true {
            totalAttempts += 1
            let beforeBytes = FileFetcher.size(of: partialPath)
            let outcome: FileFetcher.Outcome
            var streamedSHA256: String?
            if useCurlFallback, let curlPath = systemCurlExecutable(environment: env) {
                outcome = fetchWithCurlHTTP11(curl: curlPath, file: file, folder: folder,
                                              before: done, totalBytes: totalBytes, environment: env)
            } else {
                let result = fetch(file, into: folder, before: done, totalBytes: totalBytes)
                outcome = result.outcome
                streamedSHA256 = result.sha256
            }
            switch outcome {
            case .downloaded(let partial):
                ProtocolOutput.writeJSON(["event": "verifying", "name": file.name])
                let actualSHA256 = try streamedSHA256 ?? ModelFiles.sha256(of: partial)
                guard actualSHA256 == file.sha256 else {
                    try? FileManager.default.removeItem(at: partial)
                    checksumFailures += 1
                    guard checksumFailures < 3, totalAttempts < 100 else {
                        let msg = checksumFailures >= 3
                            ? "\(file.name) arrived damaged, three times"
                            : "\(file.name) arrived damaged after \(totalAttempts) attempts"
                        ProtocolOutput.writeJSON(["event": "error", "message": msg])
                        return 1
                    }
                    ProtocolOutput.writeJSON(["event": "retry", "message": "\(file.name) arrived damaged", "seconds": 0])
                    continue
                }
                try? FileManager.default.removeItem(at: final)
                try FileManager.default.moveItem(at: partial, to: final)
                done += file.bytes
            case .failed(let message, let retry):
                let afterBytes = FileFetcher.size(of: partialPath)
                let progressed = afterBytes > beforeBytes
                failures = progressed ? 1 : failures + 1
                if !useCurlFallback {
                    urlSessionFailures += 1
                    if urlSessionFailures >= 2 || shouldSwitchToCurlImmediately(message) {
                        useCurlFallback = true
                    }
                }
                guard retry, failures <= 20, totalAttempts < 100 else {
                    ProtocolOutput.writeJSON(["event": "error", "message": message])
                    return 1
                }
                // A flaky link resumes where it stopped; keep retry snappy (1 s) when bytes moved forward,
                // otherwise back off 2, 4, 8 … up to 60 s.
                let seconds = progressed ? 1 : min(60, 1 << min(failures, 6))
                ProtocolOutput.writeJSON(["event": "retry", "message": message, "seconds": seconds])
                Thread.sleep(forTimeInterval: Double(seconds))
                continue
            }
            break
        }
    }
    ProtocolOutput.writeJSON(["event": "done", "folder": folder.path])
    return 0
}

/// One try at one file: blocks until `FileFetcher` is through with it.
private func fetch(_ file: ModelFiles.File, into folder: URL, before done: Int64, totalBytes: Int64)
    -> (outcome: FileFetcher.Outcome, sha256: String?) {
    let finished = DispatchSemaphore(value: 0)
    let result = OutcomeBox()
    let fetcher = FileFetcher(file: file, folder: folder, progress: { written in
        ProtocolOutput.writeJSON(["event": "progress", "name": file.name, "bytes": written, "total": file.bytes,
                                  "all_bytes": done + written, "all_total": totalBytes])
    }, waiting: {
        ProtocolOutput.writeJSON(["event": "waiting"])
    }, done: { outcome in
        result.outcome = outcome
        finished.signal()
    })
    fetcher.start()
    finished.wait()
    let outcome = result.outcome ?? .failed("the download stopped", retry: true)
    return (outcome, fetcher.computedSHA256)
}

/// Locates the OS `curl` binary (`System32\curl.exe` on Windows, `PATH` / `/usr/bin/curl` on Linux/macOS) for HTTP/1.1 fallback.
private func systemCurlExecutable(environment: [String: String]) -> URL? {
    #if os(Windows)
    let systemRoot = IntelNPUBootstrap.envValue("SystemRoot", in: environment)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "C:\\Windows"
    let candidates = [
        URL(fileURLWithPath: systemRoot).appendingPathComponent("System32\\curl.exe"),
        URL(fileURLWithPath: "C:\\Windows\\System32\\curl.exe"),
    ]
    #else
    var candidates: [URL] = []
    if let onPath = IntelNPUBootstrap.findOnPath("curl", environment: environment) {
        candidates.append(onPath)
    }
    candidates.append(contentsOf: [
        URL(fileURLWithPath: "/usr/bin/curl"),
        URL(fileURLWithPath: "/usr/local/bin/curl"),
    ])
    #endif
    return candidates.first { IntelNPU.isExecutableRegularFile(atPath: $0.path) }
}

/// HTTP/1.1 fallback using the OS `curl` binary when `URLSession`'s HTTP/2 stream repeatedly resets behind TLS proxies.
private func fetchWithCurlHTTP11(curl: URL, file: ModelFiles.File, folder: URL,
                                 before done: Int64, totalBytes: Int64,
                                 environment: [String: String]) -> FileFetcher.Outcome {
    let partial = folder.appendingPathComponent(file.name + ".partial")
    try? FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
    let exists = FileManager.default.fileExists(atPath: partial.path)
    var existing = exists ? FileFetcher.size(of: partial) : 0
    if existing > file.bytes {
        try? FileManager.default.removeItem(at: partial)
        existing = 0
    } else if exists && existing == file.bytes {
        return .downloaded(partial)
    }

    let process = Process()
    process.executableURL = curl
    var arguments = [
        "--http1.1", "-fL", "-sS", "-C", "-",
        "--max-redirs", "10",
        "-H", "Accept-Encoding: identity",
        "--connect-timeout", "30",
        "--speed-limit", "1024", "--speed-time", "60",
        "-w", "%{http_code}",
    ]
    #if os(Windows)
    arguments.append("--ssl-revoke-best-effort")
    #endif
    arguments += [
        "-o", partial.path,
        file.url.absoluteString,
    ]
    process.arguments = arguments
    process.environment = IntelNPU.sanitizedSubprocessEnvironment(environment)

    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    process.standardInput = FileHandle.nullDevice

    do {
        try process.run()
    } catch {
        try? stdout.fileHandleForReading.close()
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForReading.close()
        try? stderr.fileHandleForWriting.close()
        return .failed("curl fallback failed to start: \(error.localizedDescription)", retry: true)
    }

    let job = IntelNPU.ProcessJob(pid: process.processIdentifier)
    ParentWatch.registerChild(job)
    defer {
        ParentWatch.unregisterChild(job)
        job.close()
    }

    let stopPoll = PollStop()
    let pollDone = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        defer { pollDone.signal() }
        var lastReported: Int64 = -1
        while !stopPoll.stopped {
            let written = FileFetcher.size(of: partial)
            if written != lastReported {
                lastReported = written
                ProtocolOutput.writeJSON(["event": "progress", "name": file.name, "bytes": written, "total": file.bytes,
                                          "all_bytes": done + written, "all_total": totalBytes])
            }
            if stopPoll.wait(timeout: 0.2) { break }
        }
    }

    let outBox = LockedDataBox()
    let errBox = LockedDataBox()
    let readGroup = DispatchGroup()
    let outHandle = SendableHandle(stdout.fileHandleForReading)
    let errHandle = SendableHandle(stderr.fileHandleForReading)
    readGroup.enter()
    Thread.detachNewThread {
        defer {
            try? outHandle.handle.close()
            readGroup.leave()
        }
        outBox.set(IntelNPU.readAllData(from: outHandle.handle, limit: 4096))
    }
    readGroup.enter()
    Thread.detachNewThread {
        defer {
            try? errHandle.handle.close()
            readGroup.leave()
        }
        errBox.set(IntelNPU.readAllData(from: errHandle.handle, limit: 256 << 10))
    }

    process.waitUntilExit()
    readGroup.wait()
    stopPoll.stop()
    pollDone.wait()

    let finalWritten = FileFetcher.size(of: partial)
    ProtocolOutput.writeJSON(["event": "progress", "name": file.name, "bytes": finalWritten, "total": file.bytes,
                              "all_bytes": done + finalWritten, "all_total": totalBytes])

    let httpCode = Int(String(decoding: outBox.get(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    if process.terminationStatus == 0 && finalWritten == file.bytes {
        return .downloaded(partial)
    }
    let msg = String(decoding: errBox.get(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    if process.terminationStatus == 0 && finalWritten != file.bytes {
        // Captive portal 200 OK HTML page or truncated/oversized clean response: delete partial immediately so next
        // retry doesn't resume onto corrupt bytes.
        try? FileManager.default.removeItem(at: partial)
        return .failed(
            "curl downloaded unexpected size (\(finalWritten) bytes, expected \(file.bytes)\(httpCode > 0 ? ", HTTP \(httpCode)" : ""))",
            retry: true
        )
    }
    if (existing > 0 && httpCode == 200) || process.terminationStatus == 33 || httpCode == 416 || finalWritten > file.bytes {
        try? FileManager.default.removeItem(at: partial)
        return .failed(msg.isEmpty ? "server rejected range request (HTTP \(httpCode == 0 ? 416 : httpCode))" : msg,
                       retry: true)
    }
    let isPermanent4xx = (400..<500).contains(httpCode) && httpCode != 429 && httpCode != 416
    let fallbackMsg = "curl exited \(process.terminationStatus)\(httpCode > 0 ? " (HTTP \(httpCode))" : "")"
    return .failed(msg.isEmpty ? fallbackMsg : msg, retry: !isPermanent4xx)
}

private final class OutcomeBox: @unchecked Sendable {   // written once, before the semaphore is signalled
    var outcome: FileFetcher.Outcome?
}

private struct SendableHandle: @unchecked Sendable {
    let handle: FileHandle
    init(_ handle: FileHandle) { self.handle = handle }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func set(_ value: Data) { lock.withLock { data = value } }
    func get() -> Data { lock.withLock { data } }
}

private final class PollStop: @unchecked Sendable {
    private let lock = NSLock()
    private let wake = DispatchSemaphore(value: 0)
    private var flag = false
    var stopped: Bool { lock.withLock { flag } }
    func stop() {
        let shouldSignal = lock.withLock { () -> Bool in
            if flag { return false }
            flag = true
            return true
        }
        if shouldSignal { wake.signal() }
    }
    func wait(timeout: TimeInterval) -> Bool {
        _ = wake.wait(timeout: .now() + timeout)
        return stopped
    }
}
