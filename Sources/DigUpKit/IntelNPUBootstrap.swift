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

/// Automatic, zero-prerequisite first-launch installer for DigUp's Intel NPU Python worker
/// (native `OpenVINO` + `tokenizers`). Runs only on Windows x64 and Linux x64 machines where `IntelNPU.detect()`
/// finds an Intel NPU and no worker Python runtime is installed yet.
///
/// Everything installs under `<appSupport>/npu-worker` (never touching system Python or global PATH):
///   1. Downloads Astral's standalone `uv` binary (pinned version + SHA-256 verified) if `uv` isn't already available.
///   2. Downloads standalone Python 3.12 via `uv` into `npu-worker/python` and creates `npu-worker/.venv`.
///   3. Installs `openvino`, `tokenizers`, `numpy`, and `pillow`.
///   4. Syncs `digup_npu_worker.py` from the bundled `helper/npu-worker` folder and writes `.ready`.
public enum IntelNPUBootstrap {
    /// Bump when the required Python packages or layout change so existing installs refresh automatically.
    public static let runtimeStamp = "openvino-npu-runtime-v2"

    /// Pinned Astral `uv` standalone release archives (verified by SHA-256 before extraction).
    public enum UV {
        public static let version = "0.13.13"

        public static let windowsX64 = ModelFiles.File(
            name: "uv-x86_64-pc-windows-msvc.zip",
            bytes: 15_732_878,
            sha256: "b656d0fee47bfac6d2656743c74131b248aaadcfa7359fa0b0c05b07d8ed576a",
            directURL: URL(string: "https://github.com/astral-sh/uv/releases/download/\(version)/uv-x86_64-pc-windows-msvc.zip")!
        )

        public static let linuxX64 = ModelFiles.File(
            name: "uv-x86_64-unknown-linux-gnu.tar.gz",
            bytes: 17_316_400,
            sha256: "f5721ccf97321af0b405ca7d615a830a332848e3dfb293bcd93e95c829ab37a9",
            directURL: URL(string: "https://github.com/astral-sh/uv/releases/download/\(version)/uv-x86_64-unknown-linux-gnu.tar.gz")!
        )

        /// The pinned `uv` archive for this host OS/architecture, or `nil` on unsupported platforms (macOS, ARM).
        public static var currentHost: ModelFiles.File? {
            #if os(Windows) && arch(x86_64)
            return windowsX64
            #elseif os(Linux) && arch(x86_64)
            return linuxX64
            #else
            return nil
            #endif
        }
    }

    /// Python packages installed into the isolated Intel NPU/GPU OpenVINO worker environment.
    public static var packages: [String] {
        [
            "openvino>=2026.4.0,<2028.0",
            "tokenizers>=0.20,<1.0",
            "numpy>=2.0,<3.0",
            "pillow>=10.4,<15.0",
        ]
    }

    public struct BootstrapError: Error, CustomStringConvertible {
        public let description: String
        public init(_ description: String) { self.description = description }
    }

    /// Ensures the Intel NPU worker directory has both `digup_npu_worker.py` and an installed Python runtime.
    /// Returns the ready worker directory. Safe to call repeatedly and concurrently across processes: returns
    /// immediately once `.ready` matches.
    public static func ensureReady(
        target: URL = IntelNPU.installedWorkerDirectory,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        onStage: (String) -> Void = { _ in }
    ) throws -> URL {
        // If a pre-bundled or user-configured external worker directory already has both script and Python, use it
        // directly. Managed installs under `target` fall through to validate `runtimeStamp` so upgrades refresh packages.
        if let existing = IntelNPU.workerDirectory(environment: environment),
           !samePath(existing, target),
           IntelNPU.pythonExecutable(in: existing, environment: environment) != nil {
            return existing
        }

        let fm = FileManager.default
        let venvDir = target.appendingPathComponent(".venv")
        if isTargetReady(target: target, venvDir: venvDir) {
            if IntelNPU.scriptSyncNeeded(in: target, environment: environment) {
                try syncWorkerScriptLocked(into: target, environment: environment, onWaiting: {
                    onStage("waiting_for_lock")
                })
            }
            return target
        }

        if envValue("DIGUP_NPU_NO_BOOTSTRAP", in: environment)?.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
            throw BootstrapError("Intel NPU auto-setup disabled by DIGUP_NPU_NO_BOOTSTRAP=1")
        }

        guard let uvArchive = UV.currentHost else {
            throw BootstrapError("Intel NPU auto-setup is supported on Windows x64 and Linux x64 only")
        }

        try fm.createDirectory(at: target, withIntermediateDirectories: true)

        return try withBootstrapLock(in: target, timeout: 600, onWaiting: { onStage("waiting_for_lock") }) {
            // Re-check inside lock in case a concurrent process finished bootstrapping while we waited.
            if isTargetReady(target: target, venvDir: venvDir) {
                try syncWorkerScript(into: target, environment: environment)
                return target
            }

            let stampFile = target.appendingPathComponent(".ready")
            try? fm.removeItem(at: stampFile)
            try syncWorkerScript(into: target, environment: environment)

            let sanitizedEnv = IntelNPU.sanitizedSubprocessEnvironment(environment)
            let uv = try ensureUV(in: target, archive: uvArchive, environment: sanitizedEnv, onStage: onStage)

            var uvEnv = sanitizedEnv
            let pythonDir = target.appendingPathComponent("python")
            let cacheDir = target.appendingPathComponent(".uv-cache")
            uvEnv["UV_PYTHON_INSTALL_DIR"] = pythonDir.path
            uvEnv["UV_PYTHON_DOWNLOADS"] = "automatic"
            uvEnv["UV_MANAGED_PYTHON"] = "1"
            uvEnv.removeValue(forKey: "UV_PYTHON_PREFERENCE")
            uvEnv["UV_LINK_MODE"] = "copy"
            uvEnv["UV_CACHE_DIR"] = cacheDir.path
            // Use the OS certificate store so uv works behind antivirus HTTPS inspection and corporate/school proxies.
            uvEnv["UV_SYSTEM_CERTS"] = "true"
            uvEnv["UV_NATIVE_TLS"] = "true"

            onStage("installing_python")
            if fm.fileExists(atPath: venvDir.path) {
                try fm.removeItem(at: venvDir)
            }
            try runProcess(
                executable: uv,
                arguments: ["venv", "--python", "3.12", "--clear", venvDir.path],
                environment: uvEnv,
                timeout: 600
            )

            // Resolve strictly inside `venvDir` so `$DIGUP_NPU_PYTHON` or `target/python` is never mutated.
            guard let venvPython = venvPythonExecutable(in: venvDir) else {
                throw BootstrapError("uv created \(venvDir.path) without a Python executable")
            }

            onStage("installing_packages")
            try runProcess(
                executable: uv,
                arguments: ["pip", "install", "--only-binary", ":all:", "--python", venvPython.path] + packages,
                environment: uvEnv,
                timeout: 600
            )

            // Remove temporary download cache to keep disk footprint tidy.
            try? fm.removeItem(at: cacheDir)
            try Data((runtimeStamp + "\n").utf8).writeReplacing(stampFile)
            return target
        }
    }

    /// Acquires the bootstrap lock and updates `digup_npu_worker.py` in `target` if the bundled copy changed.
    public static func syncWorkerScriptLocked(
        into target: URL = IntelNPU.installedWorkerDirectory,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = 30,
        onWaiting: () -> Void = {}
    ) throws {
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try withBootstrapLock(in: target, timeout: timeout, onWaiting: onWaiting) {
            try syncWorkerScript(into: target, environment: environment)
        }
    }

    private static func isTargetReady(target: URL, venvDir: URL) -> Bool {
        guard IntelNPU.hasCurrentReadyStamp(in: target) else { return false }
        return venvPythonExecutable(in: venvDir) != nil
            || IntelNPU.pythonExecutable(in: target, environment: [:]) != nil
    }

    /// Resolves the Python executable strictly inside a `.venv` directory (ignoring external env overrides).
    static func venvPythonExecutable(in venvDir: URL) -> URL? {
        #if os(Windows)
        let relative = ["Scripts/python.exe"]
        #else
        let relative = ["bin/python", "bin/python3"]
        #endif
        for path in relative {
            let candidate = venvDir.appendingPathComponent(path)
            if IntelNPU.isExecutableRegularFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    /// Copies the bundled or repository `digup_npu_worker.py` (and `pyproject.toml`) into `target` if newer or missing.
    static func syncWorkerScript(into target: URL, environment: [String: String]) throws {
        let fm = FileManager.default
        let destScript = target.appendingPathComponent("digup_npu_worker.py")
        guard let sourceScript = IntelNPU.bundledWorkerScript(environment: environment, excluding: target) else {
            if fm.fileExists(atPath: destScript.path) { return }
            throw BootstrapError("bundled digup_npu_worker.py not found")
        }
        if !samePath(sourceScript, destScript) {
            let sourceData = try Data(contentsOf: sourceScript)
            let destData = try? Data(contentsOf: destScript)
            if sourceData != destData {
                try sourceData.writeReplacing(destScript)
            }
            let sourceToml = sourceScript.deletingLastPathComponent().appendingPathComponent("pyproject.toml")
            let destToml = target.appendingPathComponent("pyproject.toml")
            if fm.fileExists(atPath: sourceToml.path),
               let tomlData = try? Data(contentsOf: sourceToml) {
                let existingToml = try? Data(contentsOf: destToml)
                if tomlData != existingToml {
                    try? tomlData.writeReplacing(destToml)
                }
            }
        }
    }

    /// Serializes concurrent `ensureReady` / script-sync runs across processes using a bounded OS file lock.
    static func withBootstrapLock<T>(
        in target: URL,
        timeout: TimeInterval = 600,
        onWaiting: () -> Void = {},
        body: () throws -> T
    ) throws -> T {
        let lockFile = target.appendingPathComponent(".bootstrap.lock")
        let deadline = ProcessInfo.processInfo.systemUptime + max(0.1, timeout)
        var notifiedWaiting = false
        #if os(Windows)
        var native = lockFile.path.replacingOccurrences(of: "/", with: "\\")
        if native.count >= 3, native.first == "\\",
           native[native.index(native.startIndex, offsetBy: 2)] == ":" {
            native.removeFirst()
        }
        let desiredAccess: DWORD = 0x8000_0000 | 0x4000_0000 // GENERIC_READ | GENERIC_WRITE
        let handle = native.withCString(encodedAs: UTF16.self) { path in
            CreateFileW(
                path,
                desiredAccess,
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(OPEN_ALWAYS),
                DWORD(FILE_ATTRIBUTE_NORMAL),
                nil
            )
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else {
            throw BootstrapError("can't open bootstrap lock \(lockFile.path)")
        }
        defer { _ = CloseHandle(handle) }
        var overlapped = OVERLAPPED()
        let tryFlags: DWORD = 0x0000_0002 | 0x0000_0001 // LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY
        while !LockFileEx(handle, tryFlags, 0, 1, 0, &overlapped) {
            let err = GetLastError()
            guard err == DWORD(ERROR_LOCK_VIOLATION) else {
                throw BootstrapError("can't lock bootstrap file \(lockFile.path) (winerror \(err))")
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                throw BootstrapError("timed out waiting for Intel NPU setup lock (\(Int(timeout.rounded()))s)")
            }
            if !notifiedWaiting {
                notifiedWaiting = true
                onWaiting()
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        defer { _ = UnlockFileEx(handle, 0, 1, 0, &overlapped) }
        return try body()
        #else
        let fd = open(lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o644))
        guard fd >= 0 else {
            throw BootstrapError("can't open bootstrap lock \(lockFile.path)")
        }
        defer {
            _ = flock(fd, LOCK_UN)
            _ = close(fd)
        }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            guard errno == EWOULDBLOCK || errno == EAGAIN else {
                throw BootstrapError("can't lock bootstrap file \(lockFile.path) (errno \(errno))")
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                throw BootstrapError("timed out waiting for Intel NPU setup lock (\(Int(timeout.rounded()))s)")
            }
            if !notifiedWaiting {
                notifiedWaiting = true
                onWaiting()
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return try body()
        #endif
    }

    /// Parses `uv --version` output (e.g. `"uv 0.13.13 (abcdef 2026-01-01)"`) into `(major, minor, patch)`.
    static func parseUVVersion(_ output: String) -> (Int, Int, Int)? {
        for token in output.split(whereSeparator: { $0.isWhitespace }) {
            let clean = token.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            let parts = clean.split(separator: ".").prefix(3).compactMap { Int($0) }
            if parts.count == 3 {
                return (parts[0], parts[1], parts[2])
            }
        }
        return nil
    }

    static func isSupportedUVVersion(_ version: (Int, Int, Int)) -> Bool {
        if version.0 != 0 { return version.0 > 0 }
        return version.1 >= 5
    }

    private static func isSupportedSystemUV(_ executable: URL, environment: [String: String]) -> Bool {
        let outcome = runProcessCapturingOutput(
            executable: executable,
            arguments: ["--version"],
            environment: environment,
            timeout: 5
        )
        guard !outcome.timedOut, outcome.exitCode == 0 else { return false }
        let out = String(decoding: outcome.stdout, as: UTF8.self)
        guard let version = parseUVVersion(out) else { return false }
        return isSupportedUVVersion(version)
    }

    /// Locates `uv` (cached in `target/bin`, supported `uv` on `PATH`, or downloaded & SHA-256 verified from GitHub Releases).
    private static func ensureUV(
        in target: URL,
        archive: ModelFiles.File,
        environment: [String: String],
        onStage: (String) -> Void
    ) throws -> URL {
        let fm = FileManager.default
        #if os(Windows)
        let binaryName = "uv.exe"
        #else
        let binaryName = "uv"
        #endif
        let binDir = target.appendingPathComponent("bin")
        let localUV = binDir.appendingPathComponent(binaryName)
        if IntelNPU.isExecutableRegularFile(atPath: localUV.path) {
            return localUV
        }
        if let onPath = findOnPath(binaryName, environment: environment),
           isSupportedSystemUV(onPath, environment: environment) {
            return onPath
        }

        onStage("downloading_uv")
        let downloadsDir = target.appendingPathComponent(".downloads")
        try fm.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: downloadsDir) }

        let (downloaded, streamedDigest) = try downloadFile(archive, into: downloadsDir, environment: environment)
        let digest = try streamedDigest ?? ModelFiles.sha256(of: downloaded)
        guard digest == archive.sha256 else {
            try? fm.removeItem(at: downloaded)
            throw BootstrapError("\(archive.name) checksum mismatch (got \(digest), expected \(archive.sha256))")
        }

        let unpackDir = downloadsDir.appendingPathComponent("unpacked")
        try fm.createDirectory(at: unpackDir, withIntermediateDirectories: true)
        #if os(Windows)
        let systemRoot = envValue("SystemRoot", in: environment) ?? "C:\\Windows"
        let tar = URL(fileURLWithPath: systemRoot).appendingPathComponent("System32\\tar.exe")
        try runProcess(executable: tar, arguments: ["-xf", downloaded.path, "-C", unpackDir.path],
                       environment: environment, timeout: 120)
        #else
        let tar = findOnPath("tar", environment: environment) ?? URL(fileURLWithPath: "/usr/bin/tar")
        try runProcess(executable: tar, arguments: ["-xzf", downloaded.path, "-C", unpackDir.path],
                       environment: environment, timeout: 120)
        #endif

        guard let extracted = findFile(named: binaryName, under: unpackDir) else {
            throw BootstrapError("\(binaryName) not found inside \(archive.name)")
        }
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
        try? fm.removeItem(at: localUV)
        try fm.moveItem(at: extracted, to: localUV)
        #if !os(Windows)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: localUV.path)
        #endif
        return localUV
    }

    /// Downloads `file` into `folder` with retries and an OS `curl --http1.1` fallback for TLS-proxy HTTP/2 resets.
    private static func downloadFile(_ file: ModelFiles.File, into folder: URL,
                                     environment: [String: String]) throws -> (url: URL, sha256: String?) {
        let partialPath = folder.appendingPathComponent(file.name + ".partial")
        let maxAttempts = 6
        var urlSessionFailures = 0
        var lastError = "download of \(file.name) stopped unexpectedly"

        for attempt in 1...maxAttempts {
            let beforeBytes = FileFetcher.size(of: partialPath)
            let outcome: FileFetcher.Outcome
            var streamedDigest: String?
            if urlSessionFailures >= 2, let curl = systemCurlExecutable(environment: environment) {
                outcome = downloadWithCurlHTTP11(curl: curl, file: file, folder: folder, environment: environment)
            } else {
                let result = fetchOnce(file, into: folder)
                outcome = result.outcome
                streamedDigest = result.sha256
            }
            switch outcome {
            case .downloaded(let partial):
                return (partial, streamedDigest)
            case .failed(let message, let retry):
                lastError = message
                urlSessionFailures += 1
                guard retry, attempt < maxAttempts else {
                    throw BootstrapError("failed to download \(file.name): \(message)")
                }
                let progressed = FileFetcher.size(of: partialPath) > beforeBytes
                let delay = progressed ? 1.0 : min(16.0, Double(1 << (attempt - 1)))
                Thread.sleep(forTimeInterval: delay)
            }
        }
        throw BootstrapError("failed to download \(file.name): \(lastError)")
    }

    private static func fetchOnce(_ file: ModelFiles.File, into folder: URL) -> (outcome: FileFetcher.Outcome, sha256: String?) {
        let finished = DispatchSemaphore(value: 0)
        let box = OutcomeBox()
        let fetcher = FileFetcher(
            file: file,
            folder: folder,
            progress: { _ in },
            waiting: {},
            done: { outcome in
                box.set(outcome)
                finished.signal()
            }
        )
        fetcher.start()
        finished.wait()
        let outcome = box.get() ?? .failed("download of \(file.name) stopped unexpectedly", retry: true)
        return (outcome, fetcher.computedSHA256)
    }

    private static func systemCurlExecutable(environment: [String: String]) -> URL? {
        #if os(Windows)
        let systemRoot = envValue("SystemRoot", in: environment) ?? "C:\\Windows"
        let candidates = [
            URL(fileURLWithPath: systemRoot).appendingPathComponent("System32\\curl.exe"),
            URL(fileURLWithPath: "C:\\Windows\\System32\\curl.exe"),
        ]
        #else
        var candidates: [URL] = []
        if let onPath = findOnPath("curl", environment: environment) { candidates.append(onPath) }
        candidates.append(contentsOf: [
            URL(fileURLWithPath: "/usr/bin/curl"),
            URL(fileURLWithPath: "/usr/local/bin/curl"),
        ])
        #endif
        return candidates.first { IntelNPU.isExecutableRegularFile(atPath: $0.path) }
    }

    private static func downloadWithCurlHTTP11(curl: URL, file: ModelFiles.File, folder: URL,
                                               environment: [String: String]) -> FileFetcher.Outcome {
        let partial = folder.appendingPathComponent(file.name + ".partial")
        try? FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        var existing = FileFetcher.size(of: partial)
        let exists = FileManager.default.fileExists(atPath: partial.path)
        if existing > file.bytes {
            try? FileManager.default.removeItem(at: partial)
            existing = 0
        } else if exists && existing == file.bytes {
            return .downloaded(partial)
        }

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
        let result = runProcessCapturingOutput(
            executable: curl,
            arguments: arguments,
            environment: IntelNPU.sanitizedSubprocessEnvironment(environment),
            timeout: 300
        )
        if result.timedOut {
            return .failed("curl timed out downloading \(file.name)", retry: true)
        }
        let httpCode = Int(String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let finalSize = FileFetcher.size(of: partial)
        if result.exitCode == 0 && finalSize == file.bytes {
            return .downloaded(partial)
        }
        // Delete corrupt/captive-portal partial if curl exited cleanly with wrong size, server ignored Range with 200,
        // or range was rejected.
        if (result.exitCode == 0 && finalSize != file.bytes)
            || (existing > 0 && httpCode == 200)
            || result.exitCode == 33 || httpCode == 416 || finalSize > file.bytes {
            try? FileManager.default.removeItem(at: partial)
        }
        let detail = result.stderrTail.isEmpty
            ? "curl exited \(result.exitCode)\(httpCode > 0 ? " (HTTP \(httpCode))" : "")"
            : result.stderrTail
        return .failed(detail, retry: true)
    }

    private struct ProcessOutcome {
        let exitCode: Int32
        let timedOut: Bool
        let stdout: Data
        let stderrTail: String
        let launchError: Error?
    }

    private static func runProcessCapturingOutput(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval,
        captureStdout: Bool = true
    ) -> ProcessOutcome {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = IntelNPU.sanitizedSubprocessEnvironment(environment)
        let stdoutPipe = captureStdout ? Pipe() : nil
        let stderrPipe = Pipe()
        #if os(Windows)
        let stdinPipe = Pipe()
        process.standardInput = stdinPipe
        #else
        process.standardInput = FileHandle.nullDevice
        #endif
        process.standardOutput = stdoutPipe ?? FileHandle.nullDevice
        process.standardError = stderrPipe
        do {
            try process.run()
        } catch {
            #if os(Windows)
            try? stdinPipe.fileHandleForReading.close()
            try? stdinPipe.fileHandleForWriting.close()
            #endif
            try? stdoutPipe?.fileHandleForReading.close()
            try? stdoutPipe?.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForWriting.close()
            return ProcessOutcome(exitCode: -1, timedOut: false, stdout: Data(),
                                  stderrTail: error.localizedDescription, launchError: error)
        }
        #if os(Windows)
        try? stdinPipe.fileHandleForWriting.close()
        #endif

        let job = IntelNPU.ProcessJob(pid: process.processIdentifier)
        defer { job.close() }

        let errReader = IntelNPU.SendableBox(stderrPipe.fileHandleForReading)
        let procBox = IntelNPU.SendableBox(process)
        let outBox = LockedDataBox()
        let errBox = LockedDataBox()
        let readGroup = DispatchGroup()
        let exited = DispatchSemaphore(value: 0)

        if let stdoutPipe {
            let outReader = IntelNPU.SendableBox(stdoutPipe.fileHandleForReading)
            readGroup.enter()
            Thread.detachNewThread {
                defer {
                    try? outReader.value.close()
                    readGroup.leave()
                }
                outBox.set(IntelNPU.readAllData(from: outReader.value, limit: 64 << 10))
            }
        }
        readGroup.enter()
        Thread.detachNewThread {
            defer {
                try? errReader.value.close()
                readGroup.leave()
            }
            errBox.set(IntelNPU.readAllData(from: errReader.value, limit: 256 << 10))
        }
        Thread.detachNewThread {
            procBox.value.waitUntilExit()
            exited.signal()
        }

        let clampedTimeout = max(0.1, timeout)
        let timedOut = exited.wait(timeout: .now() + clampedTimeout) == .timedOut
        if timedOut {
            job.terminate()
            _ = exited.wait(timeout: .now() + 2.0)
        }
        _ = readGroup.wait(timeout: .now() + 2.0)

        return ProcessOutcome(
            exitCode: timedOut ? -1 : process.terminationStatus,
            timedOut: timedOut,
            stdout: outBox.get(),
            stderrTail: IntelNPU.stderrTail(errBox.get()),
            launchError: nil
        )
    }

    static func runProcess(executable: URL, arguments: [String], environment: [String: String],
                           timeout: TimeInterval = 600) throws {
        let outcome = runProcessCapturingOutput(
            executable: executable,
            arguments: arguments,
            environment: environment,
            timeout: timeout,
            captureStdout: false
        )
        if let error = outcome.launchError {
            throw error
        }
        if outcome.timedOut {
            let suffix = outcome.stderrTail.isEmpty ? "" : ": \(outcome.stderrTail)"
            throw BootstrapError("\(executable.lastPathComponent) timed out after \(Int(timeout.rounded()))s\(suffix)")
        }
        guard outcome.exitCode == 0 else {
            throw BootstrapError("\(executable.lastPathComponent) exited \(outcome.exitCode): \(outcome.stderrTail)")
        }
    }

    public static func envValue(_ name: String, in environment: [String: String] = ProcessInfo.processInfo.environment,
                                caseInsensitive: Bool = {
        #if os(Windows)
        return true
        #else
        return false
        #endif
    }()) -> String? {
        if caseInsensitive {
            for (key, value) in environment where key.caseInsensitiveCompare(name) == .orderedSame {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return value }
            }
            return nil
        }
        if let value = environment[name], !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return value
        }
        return nil
    }

    public static func findOnPath(_ name: String, environment: [String: String] = ProcessInfo.processInfo.environment,
                                  isWindows: Bool = {
        #if os(Windows)
        return true
        #else
        return false
        #endif
    }()) -> URL? {
        let sep: Character = isWindows ? ";" : ":"
        let pathValue = envValue("PATH", in: environment, caseInsensitive: isWindows) ?? ""
        for rawEntry in pathValue.split(separator: sep) {
            var entry = rawEntry.trimmingCharacters(in: .whitespaces)
            if isWindows, entry.hasPrefix("\"") && entry.hasSuffix("\"") && entry.count >= 2 {
                entry = String(entry.dropFirst().dropLast())
            }
            guard !entry.isEmpty else { continue }
            let candidate = URL(fileURLWithPath: entry).appendingPathComponent(name)
            if IntelNPU.isExecutableRegularFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    private static func findFile(named name: String, under directory: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return nil
        }
        for case let url as URL in enumerator {
            if url.lastPathComponent.lowercased() == name.lowercased() {
                return url
            }
        }
        return nil
    }

    static func samePath(_ a: URL, _ b: URL) -> Bool {
        IntelNPU.samePath(a, b)
    }

    private final class OutcomeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: FileFetcher.Outcome?
        func set(_ value: FileFetcher.Outcome) { lock.withLock { storage = value } }
        func get() -> FileFetcher.Outcome? { lock.withLock { storage } }
    }

    private final class LockedDataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()
        func set(_ data: Data) { lock.withLock { storage = data } }
        func get() -> Data { lock.withLock { storage } }
    }
}
