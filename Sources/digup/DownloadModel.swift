import DigUpKit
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

/// Atomically promotes a verified `.partial` file into `final`. On Windows, uses `MoveFileExW` with
/// `MOVEFILE_REPLACE_EXISTING` and a brief retry loop so transient antivirus/indexer sharing violations
/// after SHA-256 verification do not abort the download.
private func promotePartialFile(from partial: URL, to final: URL) throws {
    #if os(Windows)
    let from = FileSystem.win32Path(partial.path)
    let to = FileSystem.win32Path(final.path)
    let flags = DWORD(MOVEFILE_REPLACE_EXISTING) | DWORD(MOVEFILE_WRITE_THROUGH)
    var lastError: DWORD = 0
    for attempt in 0..<40 {
        let ok = from.withCString(encodedAs: UTF16.self) { src in
            to.withCString(encodedAs: UTF16.self) { dst in
                MoveFileExW(src, dst, flags)
            }
        }
        if ok { return }
        lastError = GetLastError()
        if lastError != DWORD(ERROR_SHARING_VIOLATION),
           lastError != DWORD(ERROR_LOCK_VIOLATION),
           lastError != DWORD(ERROR_ACCESS_DENIED) {
            break
        }
        if attempt < 39 {
            Thread.sleep(forTimeInterval: 0.1)
        }
    }
    throw CLIError("failed to move \(partial.lastPathComponent) into place (Win32 error \(lastError))")
    #else
    if rename(partial.path, final.path) == 0 { return }
    try? FileManager.default.removeItem(at: final)
    try FileManager.default.moveItem(at: partial, to: final)
    #endif
}

private func runDownloadModel(_ args: Arguments) throws -> Int32 {
    let env = ProcessInfo.processInfo.environment
    let folder = args.values["--to"].map(Arguments.folderURL)
        ?? IntelNPUBootstrap.envValue("DIGUP_MODELS", in: env)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : Arguments.folderURL($0) }
        ?? ModelFiles.installed
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

    let forcedDevice = validatedForcedDevice(environment: env)
    let noOpenVINO = args.flags.contains("--no-npu") || args.flags.contains("--no-openvino")
    let openVINOOnly = args.flags.contains("--npu-only") || args.flags.contains("--openvino-only")
    let explicitCLIFlag = openVINOOnly || args.flags.contains("--npu") || args.flags.contains("--openvino")
    let explicitForcedOpenVINO = forcedDevice == "npu" || forcedDevice == "intel-gpu"
    let explicitOpenVINO = explicitCLIFlag || explicitForcedOpenVINO

    let detectedNPU = IntelNPU.detect(environment: env)
    let detectedIntelGPU = IntelNPU.detectGPU(environment: env)
    let npuAccessError = detectedNPU == nil ? IntelNPU.accessError(environment: env) : nil
    let gpuAccessError = detectedIntelGPU == nil ? IntelNPU.gpuAccessError(environment: env) : nil
    let autoOpenVINO = !noOpenVINO && forcedDevice != "cpu" && forcedDevice != "gpu"
        && (detectedNPU != nil || detectedIntelGPU != nil)

    let hardwareLabel: String = {
        if detectedNPU != nil && detectedIntelGPU != nil { return "Intel NPU & GPU" }
        if detectedNPU != nil { return "Intel NPU" }
        if detectedIntelGPU != nil { return "Intel GPU" }
        if forcedDevice == "intel-gpu" { return "Intel GPU" }
        if forcedDevice == "npu" || args.flags.contains("--npu") || args.flags.contains("--npu-only") {
            return "Intel NPU"
        }
        return "Intel NPU & GPU"
    }()

    var required: [ModelFiles.File] = openVINOOnly ? [] : ModelFiles.all
    if !noOpenVINO, explicitOpenVINO || autoOpenVINO {
        if forcedDevice == "npu", detectedNPU == nil, let npuAccessError {
            try? FileHandle.standardError.write(contentsOf: Data("intel npu skipped: \(npuAccessError)\n".utf8))
            ProtocolOutput.writeJSON(["event": "error", "message": "Intel NPU unavailable: \(npuAccessError)"])
            return 1
        }
        if forcedDevice == "intel-gpu", detectedIntelGPU == nil, let gpuAccessError {
            try? FileHandle.standardError.write(contentsOf: Data("intel gpu skipped: \(gpuAccessError)\n".utf8))
            ProtocolOutput.writeJSON(["event": "error", "message": "Intel GPU unavailable: \(gpuAccessError)"])
            return 1
        }
        let combinedAccessError = [npuAccessError, gpuAccessError].compactMap { $0 }.joined(separator: "; ")
        if detectedNPU == nil && detectedIntelGPU == nil && !combinedAccessError.isEmpty {
            try? FileHandle.standardError.write(contentsOf: Data("openvino skipped: \(combinedAccessError)\n".utf8))
            if explicitOpenVINO {
                ProtocolOutput.writeJSON(["event": "error", "message": "Intel OpenVINO hardware unavailable: \(combinedAccessError)"])
                return 1
            }
            ProtocolOutput.writeJSON(["event": "npu_unavailable", "reason": combinedAccessError])
        } else {
            do {
                let workerDir = try IntelNPUBootstrap.ensureReady(environment: env) { stage in
                    ProtocolOutput.writeJSON(["event": "npu_setup", "stage": stage, "hardware": hardwareLabel])
                }
                ProtocolOutput.writeJSON(["event": "npu_setup", "stage": "probing", "hardware": hardwareLabel])
                var probe = IntelNPU.probe(workerDir: workerDir, environment: env, timeout: 90, device: "AUTO")
                if !probe.npuAvailable && !probe.gpuAvailable && probe.error?.contains("timed out") == true {
                    try? FileHandle.standardError.write(
                        contentsOf: Data("openvino cold probe timed out (\(probe.error ?? "")); retrying once...\n".utf8)
                    )
                    probe = IntelNPU.probe(workerDir: workerDir, environment: env, timeout: 60, device: "AUTO")
                }
                if forcedDevice == "intel-gpu" && !probe.gpuAvailable {
                    let detail = probe.gpuError ?? gpuAccessError ?? probe.error
                        ?? "OpenVINO did not detect a usable Intel GPU"
                    ProtocolOutput.writeJSON(["event": "error", "message": "Intel GPU unavailable via OpenVINO: \(detail)"])
                    return 1
                }
                if forcedDevice == "npu" && !probe.npuAvailable {
                    let detail = probe.error ?? npuAccessError
                        ?? "OpenVINO did not detect a usable Intel NPU"
                    ProtocolOutput.writeJSON(["event": "error", "message": "Intel NPU unavailable via OpenVINO: \(detail)"])
                    return 1
                }
                if probe.npuAvailable || probe.gpuAvailable || explicitCLIFlag {
                    required.append(contentsOf: ModelFiles.IntelNPU.all)
                } else {
                    let reasons = [probe.error, probe.gpuError]
                        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    let reason = reasons.isEmpty ? "Intel OpenVINO accelerator is not ready" : reasons.joined(separator: "; ")
                    try? FileHandle.standardError.write(contentsOf: Data("openvino skipped: \(reason)\n".utf8))
                    ProtocolOutput.writeJSON(["event": "npu_unavailable", "reason": reason])
                }
            } catch {
                if explicitOpenVINO {
                    ProtocolOutput.writeJSON(["event": "error", "message": "OpenVINO setup failed: \(error)"])
                    return 1
                }
                try? FileHandle.standardError.write(contentsOf: Data("openvino setup skipped: \(error)\n".utf8))
                ProtocolOutput.writeJSON(["event": "npu_unavailable", "reason": "\(error)"])
            }
        }
    } else if !noOpenVINO, forcedDevice != "cpu", forcedDevice != "gpu" {
        // Hardware is present on Linux but lacks /dev/accel or /dev/dri R/W permission (`render` group).
        let accessErrors = [npuAccessError, gpuAccessError].compactMap { $0 }
        if !accessErrors.isEmpty {
            let combined = accessErrors.joined(separator: "; ")
            try? FileHandle.standardError.write(contentsOf: Data("openvino skipped: \(combined)\n".utf8))
            ProtocolOutput.writeJSON(["event": "npu_unavailable", "reason": combined])
        }
    }

    let totalBytes = required.reduce(Int64(0)) { $0 + $1.bytes }
    let missing = ModelFiles.missing(in: folder, files: required)
    var done = totalBytes - missing.reduce(0) { $0 + $1.bytes }
    // Hoist curl HTTP/1.1 fallback across all files so a TLS/HTTP2-resetting proxy doesn't stall every file twice.
    var useCurlFallback = false

    for file in missing {
        let final = folder.appendingPathComponent(file.name)
        try FileManager.default.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let cached = ModelFiles.cachedCopy(of: file, environment: env) {
            let source = cached.resolvingSymlinksInPath()
            if (try? ModelFiles.sha256(of: source)) == file.sha256 {
                ProtocolOutput.writeJSON(["event": "file", "name": file.name, "bytes": file.bytes, "from": "cache"])
                let partial = folder.appendingPathComponent(file.name + ".partial")
                try? FileManager.default.removeItem(at: partial)
                try FileManager.default.copyItem(at: source, to: partial)
                try promotePartialFile(from: partial, to: final)
                done += file.bytes
                continue
            }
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
                try promotePartialFile(from: partial, to: final)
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
    #if os(Windows)
    // Use an immediately-closed anonymous pipe instead of `FileHandle.nullDevice` (non-inheritable on Windows).
    let stdinPipe = Pipe()
    process.standardInput = stdinPipe
    #else
    process.standardInput = FileHandle.nullDevice
    #endif

    do {
        try process.run()
    } catch {
        #if os(Windows)
        try? stdinPipe.fileHandleForReading.close()
        try? stdinPipe.fileHandleForWriting.close()
        #endif
        try? stdout.fileHandleForReading.close()
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForReading.close()
        try? stderr.fileHandleForWriting.close()
        return .failed("curl fallback failed to start: \(error.localizedDescription)", retry: true)
    }
    #if os(Windows)
    try? stdinPipe.fileHandleForWriting.close()
    #endif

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

    let exited = DispatchSemaphore(value: 0)
    let procBox = SendableProcess(process)
    Thread.detachNewThread {
        procBox.process.waitUntilExit()
        exited.signal()
    }

    let maxWallTime: TimeInterval = 1800
    let maxStallTime: TimeInterval = 120
    let startedAt = ProcessInfo.processInfo.systemUptime
    var lastProgressAt = startedAt
    var lastBytes = existing
    var timedOut = false
    var stallTimedOut = false
    while exited.wait(timeout: .now() + 1.0) == .timedOut {
        let now = ProcessInfo.processInfo.systemUptime
        let currentBytes = FileFetcher.size(of: partial)
        if currentBytes > lastBytes {
            lastBytes = currentBytes
            lastProgressAt = now
        }
        if now - startedAt >= maxWallTime {
            timedOut = true
            job.terminate()
            _ = exited.wait(timeout: .now() + 2.0)
            break
        }
        if now - lastProgressAt >= maxStallTime {
            stallTimedOut = true
            job.terminate()
            _ = exited.wait(timeout: .now() + 2.0)
            break
        }
    }
    _ = readGroup.wait(timeout: .now() + 2.0)
    stopPoll.stop()
    pollDone.wait()

    if timedOut {
        return .failed("curl timed out downloading \(file.name) after \(Int(maxWallTime))s", retry: true)
    }
    if stallTimedOut {
        return .failed("curl stalled downloading \(file.name) for \(Int(maxStallTime))s", retry: true)
    }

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

private struct SendableProcess: @unchecked Sendable {
    let process: Process
    init(_ process: Process) { self.process = process }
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
