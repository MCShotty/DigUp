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
    do {
        return try runDownloadModel(args)
    } catch {
        emit(["event": "error", "message": "\(error)"])
        return 1
    }
}

private func runDownloadModel(_ args: Arguments) throws -> Int32 {
    let env = ProcessInfo.processInfo.environment
    let folder = args.values["--to"].map(Arguments.folderURL)
        ?? env["DIGUP_MODELS"].flatMap { $0.isEmpty ? nil : Arguments.folderURL($0) }
        ?? ModelFiles.installed
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

    let forcedDevice = env["DIGUP_DEVICE"]?.lowercased()
    let npuOnly = args.flags.contains("--npu-only")
    let explicitNPU = npuOnly || args.flags.contains("--npu") || forcedDevice == "npu"
    let autoNPU = !args.flags.contains("--no-npu") && forcedDevice != "cpu" && forcedDevice != "gpu"
        && IntelNPU.detect(environment: env) != nil

    var required: [ModelFiles.File] = npuOnly ? [] : ModelFiles.all
    if !args.flags.contains("--no-npu"), explicitNPU || autoNPU {
        do {
            let workerDir = try IntelNPUBootstrap.ensureReady(environment: env) { stage in
                emit(["event": "npu_setup", "stage": stage])
            }
            emit(["event": "npu_setup", "stage": "probing"])
            let probe = IntelNPU.probe(workerDir: workerDir, environment: env)
            if probe.available || explicitNPU {
                required.append(contentsOf: ModelFiles.IntelNPU.all)
            } else {
                let reason = probe.error ?? "Intel NPU is not ready"
                try? FileHandle.standardError.write(contentsOf: Data("intel npu skipped: \(reason)\n".utf8))
                emit(["event": "npu_unavailable", "reason": reason])
            }
        } catch {
            if explicitNPU {
                emit(["event": "error", "message": "Intel NPU setup failed: \(error)"])
                return 1
            }
            try? FileHandle.standardError.write(contentsOf: Data("intel npu setup skipped: \(error)\n".utf8))
            emit(["event": "npu_unavailable", "reason": "\(error)"])
        }
    }

    let totalBytes = required.reduce(Int64(0)) { $0 + $1.bytes }
    let missing = ModelFiles.missing(in: folder, files: required)
    var done = totalBytes - missing.reduce(0) { $0 + $1.bytes }
    for file in missing {
        let final = folder.appendingPathComponent(file.name)
        try FileManager.default.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let cached = ModelFiles.cachedCopy(of: file), (try? ModelFiles.sha256(of: cached)) == file.sha256 {
            emit(["event": "file", "name": file.name, "bytes": file.bytes, "from": "cache"])
            let partial = folder.appendingPathComponent(file.name + ".partial")
            try? FileManager.default.removeItem(at: partial)
            try FileManager.default.copyItem(at: cached, to: partial)
            try FileManager.default.moveItem(at: partial, to: final)
            done += file.bytes
            continue
        }
        emit(["event": "file", "name": file.name, "bytes": file.bytes, "from": "download"])
        var failures = 0
        var checksumFailures = 0
        var totalAttempts = 0
        var urlSessionResets = 0
        let partialPath = folder.appendingPathComponent(file.name + ".partial")
        while true {
            totalAttempts += 1
            let beforeBytes = FileFetcher.size(of: partialPath)
            let outcome: FileFetcher.Outcome
            if urlSessionResets >= 2, let curlPath = systemCurlExecutable() {
                outcome = fetchWithCurlHTTP11(curl: curlPath, file: file, folder: folder,
                                              before: done, totalBytes: totalBytes)
            } else {
                outcome = fetch(file, into: folder, before: done, totalBytes: totalBytes)
            }
            switch outcome {
            case .downloaded(let partial):
                emit(["event": "verifying", "name": file.name])
                guard try ModelFiles.sha256(of: partial) == file.sha256 else {
                    try? FileManager.default.removeItem(at: partial)
                    checksumFailures += 1
                    guard checksumFailures < 3, totalAttempts < 100 else {
                        let msg = checksumFailures >= 3
                            ? "\(file.name) arrived damaged, three times"
                            : "\(file.name) arrived damaged after \(totalAttempts) attempts"
                        emit(["event": "error", "message": msg])
                        return 1
                    }
                    emit(["event": "retry", "message": "\(file.name) arrived damaged", "seconds": 0])
                    continue
                }
                try? FileManager.default.removeItem(at: final)
                try FileManager.default.moveItem(at: partial, to: final)
                done += file.bytes
            case .failed(let message, let retry):
                let afterBytes = FileFetcher.size(of: partialPath)
                let progressed = afterBytes > beforeBytes
                failures = progressed ? 1 : failures + 1
                urlSessionResets += 1
                guard retry, failures <= 20, totalAttempts < 100 else {
                    emit(["event": "error", "message": message])
                    return 1
                }
                // A flaky link resumes where it stopped; keep retry snappy (1 s) when bytes moved forward,
                // otherwise back off 2, 4, 8 … up to 60 s.
                let seconds = progressed ? 1 : min(60, 1 << min(failures, 6))
                emit(["event": "retry", "message": message, "seconds": seconds])
                Thread.sleep(forTimeInterval: Double(seconds))
                continue
            }
            break
        }
    }
    emit(["event": "done", "folder": folder.path])
    return 0
}

/// One try at one file: blocks until `FileFetcher` is through with it.
private func fetch(_ file: ModelFiles.File, into folder: URL, before done: Int64, totalBytes: Int64) -> FileFetcher.Outcome {
    let finished = DispatchSemaphore(value: 0)
    let result = OutcomeBox()
    let fetcher = FileFetcher(file: file, folder: folder, progress: { written in
        emit(["event": "progress", "name": file.name, "bytes": written, "total": file.bytes,
              "all_bytes": done + written, "all_total": totalBytes])
    }, waiting: {
        emit(["event": "waiting"])
    }, done: { outcome in
        result.outcome = outcome
        finished.signal()
    })
    fetcher.start()
    finished.wait()
    return result.outcome ?? .failed("the download stopped", retry: true)
}

/// Locates the OS `curl` binary (`System32\curl.exe` on Windows, `/usr/bin/curl` on Linux/macOS) for HTTP/1.1 fallback.
private func systemCurlExecutable() -> URL? {
    #if os(Windows)
    let systemRoot = ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows"
    let candidates = [
        URL(fileURLWithPath: systemRoot).appendingPathComponent("System32\\curl.exe"),
        URL(fileURLWithPath: "C:\\Windows\\System32\\curl.exe"),
    ]
    #else
    let candidates = [
        URL(fileURLWithPath: "/usr/bin/curl"),
        URL(fileURLWithPath: "/usr/local/bin/curl"),
    ]
    #endif
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
}

/// HTTP/1.1 fallback using the OS `curl` binary when `URLSession`'s HTTP/2 stream repeatedly resets behind TLS proxies.
private func fetchWithCurlHTTP11(curl: URL, file: ModelFiles.File, folder: URL,
                                 before done: Int64, totalBytes: Int64) -> FileFetcher.Outcome {
    let partial = folder.appendingPathComponent(file.name + ".partial")
    try? FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
    let existing = FileFetcher.size(of: partial)
    if existing > file.bytes {
        try? FileManager.default.removeItem(at: partial)
    } else if existing == file.bytes {
        return .downloaded(partial)
    }

    let process = Process()
    process.executableURL = curl
    process.arguments = [
        "--http1.1", "-fL", "-sS", "-C", "-",
        "--connect-timeout", "30",
        "--speed-limit", "1024", "--speed-time", "60",
        "-w", "%{http_code}",
        "-o", partial.path,
        file.url.absoluteString,
    ]
    #if os(Linux)
    var env = ProcessInfo.processInfo.environment
    if let appDir = env["APPDIR"], !appDir.isEmpty, appDir != "/" {
        let appPrefix = appDir.hasSuffix("/") ? appDir : appDir + "/"
        for key in ["LD_LIBRARY_PATH", "PYTHONPATH"] {
            if let value = env[key] {
                let filtered = value.split(separator: ":").filter { entry in
                    entry != appDir && !entry.hasPrefix(appPrefix)
                }.joined(separator: ":")
                if filtered.isEmpty { env.removeValue(forKey: key) } else { env[key] = filtered }
            }
        }
        process.environment = env
    }
    #endif
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    process.standardInput = FileHandle.nullDevice

    do {
        try process.run()
    } catch {
        return .failed("curl fallback failed to start: \(error.localizedDescription)", retry: true)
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
                emit(["event": "progress", "name": file.name, "bytes": written, "total": file.bytes,
                      "all_bytes": done + written, "all_total": totalBytes])
            }
            if stopPoll.wait(timeout: 0.2) { break }
        }
    }

    let errData = (try? stderr.fileHandleForReading.readToEnd()) ?? Data()
    let outData = (try? stdout.fileHandleForReading.readToEnd()) ?? Data()
    process.waitUntilExit()
    stopPoll.stop()
    pollDone.wait()

    let finalWritten = FileFetcher.size(of: partial)
    emit(["event": "progress", "name": file.name, "bytes": finalWritten, "total": file.bytes,
          "all_bytes": done + finalWritten, "all_total": totalBytes])

    let httpCode = Int(String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    if process.terminationStatus == 0 && finalWritten == file.bytes {
        return .downloaded(partial)
    }
    if process.terminationStatus == 0 && finalWritten > file.bytes {
        try? FileManager.default.removeItem(at: partial)
        return .failed("curl downloaded more bytes than expected", retry: true)
    }
    let msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    if process.terminationStatus == 33 || httpCode == 416 {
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
