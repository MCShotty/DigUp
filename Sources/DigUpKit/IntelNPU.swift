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

/// Intel NPU (Intel AI Boost) detection and native OpenVINO worker discovery on Windows and Linux.
///
/// The Intel NPU runs EmbeddingGemma 2 through native OpenVINO static-shape ONNX graphs
/// (`worker/intel-npu/digup_npu_worker.py`), speaking DigUp's standard `EmbeddingWorker` JSON-lines protocol.
public enum IntelNPU {
    /// Intel NPU silicon generation (Meteor Lake, Arrow Lake, Lunar Lake, Panther Lake, or newer).
    public enum Generation: String, Sendable, Equatable, Codable {
        case meteorLake
        case arrowLake
        case lunarLake
        case pantherLake
        case generic

        /// Legacy compatibility flag kept for older callers.
        public var usesPrecompiledPTL: Bool { self == .pantherLake }
    }

    public struct Device: Sendable, Equatable {
        public let generation: Generation
        public let name: String
        public let pciDeviceID: String?

        public init(generation: Generation, name: String, pciDeviceID: String? = nil) {
            self.generation = generation
            self.name = name
            self.pciDeviceID = pciDeviceID
        }
    }

    public struct ProbeResult: Sendable, Equatable, Decodable {
        public let available: Bool
        public let devices: [String]
        public let npuName: String?
        public let npuArch: String?
        public let openvinoVersion: String?
        public let error: String?

        enum CodingKeys: String, CodingKey {
            case available
            case devices
            case npuName = "npu_name"
            case npuArch = "npu_arch"
            case openvinoVersion = "openvino_version"
            case error
        }

        public init(available: Bool, devices: [String] = [], npuName: String? = nil,
                    npuArch: String? = nil, openvinoVersion: String? = nil, error: String? = nil) {
            self.available = available
            self.devices = devices
            self.npuName = npuName
            self.npuArch = npuArch
            self.openvinoVersion = openvinoVersion
            self.error = error
        }
    }

    /// Static `WorkerInfo` matching `worker/intel-npu/digup_npu_worker.py`, known without starting Python.
    public static let modelInfo = WorkerInfo(
        model: "google/embeddinggemma-2",
        revision: ModelFiles.IntelNPU.revision,
        runtime: "openvino-intel-npu-v2",
        dtype: "ov-int8+fp32",
        dim: Vectors.dimension,
        textOnly: false,
        loadSeconds: nil
    )

    /// Known Intel NPU PCI device IDs (vendor 0x8086).
    public static func generation(forPCIDeviceID raw: String) -> Generation? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "0x", with: "")
        switch normalized {
        case "7d1d": return .meteorLake
        case "ad1d": return .arrowLake
        case "643e": return .lunarLake
        case "b03e", "b03f": return .pantherLake
        case "fd3e", "d71d": return .generic
        default: return nil
        }
    }

    /// Detects an Intel NPU on this computer (Linux `/sys/class/accel` with `intel_vpu` + R/W `/dev/accel`,
    /// Windows present/started PCI device).
    /// Respects `DIGUP_INTEL_NPU` (`0`/`false` disables, `ptl`/`lnl`/`arl`/`mtl`/`1` overrides for testing).
    public static func detect(environment: [String: String] = ProcessInfo.processInfo.environment) -> Device? {
        if let override = IntelNPUBootstrap.envValue("DIGUP_INTEL_NPU", in: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !override.isEmpty {
            switch override {
            case "0", "false", "off", "no":
                return nil
            case "ptl", "panther", "pantherlake":
                return Device(generation: .pantherLake, name: "Intel NPU (Panther Lake)", pciDeviceID: "0xb03e")
            case "lnl", "lunar", "lunarlake":
                return Device(generation: .lunarLake, name: "Intel NPU (Lunar Lake)", pciDeviceID: "0x643e")
            case "arl", "arrow", "arrowlake":
                return Device(generation: .arrowLake, name: "Intel NPU (Arrow Lake)", pciDeviceID: "0xad1d")
            case "mtl", "meteor", "meteorlake":
                return Device(generation: .meteorLake, name: "Intel NPU (Meteor Lake)", pciDeviceID: "0x7d1d")
            default:
                return Device(generation: .generic, name: "Intel NPU", pciDeviceID: nil)
            }
        }
        #if os(Linux)
        return detectLinux()
        #elseif os(Windows)
        return detectWindows()
        #else
        return nil
        #endif
    }

    /// Returns an actionable permission diagnostic when Intel NPU hardware is present on Linux (`/dev/accel/*`
    /// with `intel_vpu`) but the current user lacks read/write access (e.g., not in the `render` group).
    public static func accessError(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let override = IntelNPUBootstrap.envValue("DIGUP_INTEL_NPU", in: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["0", "false", "off", "no"].contains(override) {
            return nil
        }
        #if os(Linux)
        return linuxAccessError()
        #else
        return nil
        #endif
    }

    /// Where auto-bootstrapped Intel NPU worker files live on this computer (`<appSupport>/npu-worker`).
    public static var installedWorkerDirectory: URL {
        AppPaths.applicationSupport.appendingPathComponent("npu-worker")
    }

    /// Candidate directories searched for the Intel NPU worker, in priority order.
    static func candidateWorkerDirectories(environment: [String: String] = ProcessInfo.processInfo.environment) -> [URL] {
        var candidates: [URL] = []
        if let chosen = IntelNPUBootstrap.envValue("DIGUP_NPU_WORKER_DIR", in: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !chosen.isEmpty {
            candidates.append(URL(fileURLWithPath: chosen))
        }
        if let executable = Bundle.main.executableURL {
            candidates.append(executable.deletingLastPathComponent().appendingPathComponent("npu-worker"))
        }
        candidates.append(installedWorkerDirectory)
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("worker/intel-npu"))
        return candidates
    }

    /// Locates the bundled or repo `digup_npu_worker.py` script (even before a Python runtime is installed).
    /// Searches source locations ahead of `installedWorkerDirectory` and skips `excluding` when syncing into a target.
    public static func bundledWorkerScript(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        excluding: URL? = nil
    ) -> URL? {
        var sources: [URL] = []
        if let chosen = IntelNPUBootstrap.envValue("DIGUP_NPU_WORKER_DIR", in: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !chosen.isEmpty {
            sources.append(URL(fileURLWithPath: chosen))
        }
        if let executable = Bundle.main.executableURL {
            sources.append(executable.deletingLastPathComponent().appendingPathComponent("npu-worker"))
        }
        sources.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("worker/intel-npu"))
        sources.append(installedWorkerDirectory)
        for folder in sources {
            if let excluding, samePath(folder, excluding) { continue }
            let script = folder.appendingPathComponent("digup_npu_worker.py")
            if FileManager.default.fileExists(atPath: script.path) {
                return script
            }
        }
        return nil
    }

    /// True when a bundled/source `digup_npu_worker.py` exists and differs from the copy installed in `folder`.
    public static func scriptSyncNeeded(
        in folder: URL = installedWorkerDirectory,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let dest = folder.appendingPathComponent("digup_npu_worker.py")
        guard let source = bundledWorkerScript(environment: environment, excluding: folder),
              !samePath(source, dest),
              let sourceData = try? Data(contentsOf: source) else {
            return false
        }
        let destData = try? Data(contentsOf: dest)
        return sourceData != destData
    }

    /// Where the OpenVINO Intel NPU worker (`digup_npu_worker.py`) lives.
    /// Prefers a directory that already has BOTH `digup_npu_worker.py` and an executable Python runtime, so an
    /// auto-bootstrapped runtime in `<appSupport>/npu-worker` is chosen ahead of a script-only `<exe>/npu-worker`.
    /// Requires `.ready == IntelNPUBootstrap.runtimeStamp` before accepting `installedWorkerDirectory`.
    public static func workerDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let candidates = candidateWorkerDirectories(environment: environment)
        let managed = installedWorkerDirectory
        func isAcceptableManaged(_ folder: URL) -> Bool {
            !samePath(folder, managed) || hasCurrentReadyStamp(in: folder)
        }
        for folder in candidates {
            guard isAcceptableManaged(folder) else { continue }
            let script = folder.appendingPathComponent("digup_npu_worker.py")
            if FileManager.default.fileExists(atPath: script.path),
               pythonExecutable(in: folder, environment: environment) != nil {
                return folder
            }
        }
        for folder in candidates {
            guard isAcceptableManaged(folder) else { continue }
            let script = folder.appendingPathComponent("digup_npu_worker.py")
            if FileManager.default.fileExists(atPath: script.path) {
                return folder
            }
        }
        return nil
    }

    /// The Python interpreter for an Intel NPU worker folder: `$DIGUP_NPU_PYTHON`, `.venv/`, or bundled `python/`.
    public static func pythonExecutable(in folder: URL,
                                        environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        if let chosen = IntelNPUBootstrap.envValue("DIGUP_NPU_PYTHON", in: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !chosen.isEmpty {
            let url = URL(fileURLWithPath: chosen)
            if isExecutableRegularFile(atPath: url.path) { return url }
        }
        #if os(Windows)
        let relative = [".venv/Scripts/python.exe", "python/python.exe"]
        #else
        let relative = [".venv/bin/python", ".venv/bin/python3", "python/bin/python3", "python/bin/python"]
        #endif
        for path in relative {
            let candidate = folder.appendingPathComponent(path)
            if isExecutableRegularFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    /// Persistent compilation cache folder for OpenVINO NPU blobs.
    public static func cacheDirectory(in indexFolder: URL) -> URL {
        indexFolder.appendingPathComponent("openvino-npu-cache")
    }

    /// All 8 static ONNX stages compiled by `digup_npu_worker.py`.
    public static let expectedCacheStages: [String] = [
        "text_q32", "text_d256",
        "vision_70", "vision_140",
        "image_text_70", "image_text_140",
        "audio_10s", "audio_text_250",
    ]

    /// Inspects `openvino-npu-cache` inside `indexFolder` and returns which stages have compiled `.blob` files
    /// for `device` (default `"NPU"`) plus total regular-file bytes in those stage directories.
    public static func cachedStages(in indexFolder: URL, device: String = "NPU") -> (stages: [String], bytes: Int64) {
        let root = cacheDirectory(in: indexFolder)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: root.path) else {
            return ([], 0)
        }
        let rev12 = String(ModelFiles.IntelNPU.revision.prefix(12))
        let sanitizedDevice = String(device.map { ($0.isASCII && ($0.isLetter || $0.isNumber)) ? $0 : "_" })
        let expectedByEntry = Dictionary(uniqueKeysWithValues: expectedCacheStages.map {
            ("\(rev12)-\(sanitizedDevice)-\($0)", $0)
        })
        var found = Set<String>()
        var totalBytes: Int64 = 0
        for entry in entries {
            guard let stage = expectedByEntry[entry] else { continue }
            let dir = root.appendingPathComponent(entry)
            guard let files = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            var hasBlob = false
            for file in files {
                let fileURL = dir.appendingPathComponent(file)
                guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                      (attrs[.type] as? FileAttributeType) == .typeRegular,
                      let size = (attrs[.size] as? NSNumber)?.int64Value else { continue }
                totalBytes += size
                if size > 0 && file.hasSuffix(".blob") { hasBlob = true }
            }
            if hasBlob {
                found.insert(stage)
            }
        }
        return (expectedCacheStages.filter { found.contains($0) }, totalBytes)
    }

    /// Probes the Intel NPU worker (`--probe`) to verify OpenVINO sees an Intel NPU, bounded by `timeout`.
    public static func probe(workerDir: URL? = nil,
                             environment: [String: String] = ProcessInfo.processInfo.environment,
                             timeout: TimeInterval = 15) -> ProbeResult {
        guard let folder = workerDir ?? workerDirectory(environment: environment) else {
            return ProbeResult(available: false, error: "Intel NPU worker directory not found")
        }
        guard let python = pythonExecutable(in: folder, environment: environment) else {
            return ProbeResult(available: false, error: "Intel NPU worker Python environment missing in \(folder.path)")
        }
        let script = folder.appendingPathComponent("digup_npu_worker.py")
        guard FileManager.default.fileExists(atPath: script.path) else {
            return ProbeResult(available: false, error: "missing \(script.path)")
        }

        let process = Process()
        process.executableURL = python
        process.arguments = ["-I", "-u", script.path, "--probe"]
        process.environment = sanitizedSubprocessEnvironment(environment)
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            try? stdout.fileHandleForReading.close()
            try? stdout.fileHandleForWriting.close()
            try? stderr.fileHandleForReading.close()
            try? stderr.fileHandleForWriting.close()
            return ProbeResult(available: false, error: "can't run Intel NPU probe: \(error)")
        }

        let job = ProcessJob(pid: process.processIdentifier)
        defer { job.close() }

        let outBox = LockedDataBox()
        let errBox = LockedDataBox()
        let readGroup = DispatchGroup()
        let exited = DispatchSemaphore(value: 0)
        let outReader = SendableBox(stdout.fileHandleForReading)
        let errReader = SendableBox(stderr.fileHandleForReading)
        let procBox = SendableBox(process)

        readGroup.enter()
        Thread.detachNewThread {
            defer {
                try? outReader.value.close()
                readGroup.leave()
            }
            outBox.set(Self.readAllData(from: outReader.value, limit: 1 << 20))
        }
        readGroup.enter()
        Thread.detachNewThread {
            defer {
                try? errReader.value.close()
                readGroup.leave()
            }
            errBox.set(Self.readAllData(from: errReader.value, limit: 256 << 10))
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

        let errTail = Self.stderrTail(errBox.get())
        if timedOut {
            let suffix = errTail.isEmpty ? "" : ": \(errTail)"
            return ProbeResult(
                available: false,
                error: "Intel NPU probe timed out after \(Int(clampedTimeout.rounded()))s\(suffix)"
            )
        }

        let outLines = String(decoding: outBox.get(), as: UTF8.self)
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .reversed()
        for rawLine in outLines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("{"),
               let decoded = try? JSONDecoder().decode(ProbeResult.self, from: Data(line.utf8)) {
                #if os(Linux)
                if !decoded.available, let permHint = Self.linuxAccessError() {
                    let combined = decoded.error.map { "\($0) (\(permHint))" } ?? permHint
                    return ProbeResult(
                        available: false,
                        devices: decoded.devices,
                        npuName: decoded.npuName,
                        npuArch: decoded.npuArch,
                        openvinoVersion: decoded.openvinoVersion,
                        error: combined
                    )
                }
                #endif
                return decoded
            }
        }
        let detail = errTail.isEmpty ? "" : ": \(errTail)"
        return ProbeResult(
            available: false,
            error: "Intel NPU probe returned unexpected output (exit \(process.terminationStatus))\(detail)"
        )
    }

    // MARK: Shared subprocess & path helpers

    /// Tracks a spawned child process tree for clean termination (Windows Job Object, POSIX process-group / Linux descendants).
    public final class ProcessJob: @unchecked Sendable {
        public let pid: Int32
        #if os(Windows)
        private let lock = NSLock()
        private var jobHandle: HANDLE?
        #endif

        public init(pid: Int32) {
            self.pid = pid
            #if os(Windows)
            guard pid > 0, let job = CreateJobObjectW(nil, nil) else { return }
            var info = JOBOBJECT_EXTENDED_LIMIT_INFORMATION()
            info.BasicLimitInformation.LimitFlags = DWORD(0x0000_2000) // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            let configured = SetInformationJobObject(
                job,
                JobObjectExtendedLimitInformation,
                &info,
                DWORD(MemoryLayout<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>.size)
            )
            guard configured else {
                _ = CloseHandle(job)
                return
            }
            let access: DWORD = 0x0100 | 0x0001 // PROCESS_SET_QUOTA | PROCESS_TERMINATE
            guard let procHandle = OpenProcess(access, false, DWORD(pid)) else {
                _ = CloseHandle(job)
                return
            }
            let assigned = AssignProcessToJobObject(job, procHandle)
            _ = CloseHandle(procHandle)
            guard assigned else {
                _ = CloseHandle(job)
                return
            }
            lock.withLock { jobHandle = job }
            #endif
        }

        deinit { close() }

        public func terminate() {
            guard pid > 0 else { return }
            #if os(Windows)
            let handle = lock.withLock { () -> HANDLE? in
                let h = jobHandle
                jobHandle = nil
                return h
            }
            if let handle {
                _ = TerminateJobObject(handle, UINT(1))
                _ = CloseHandle(handle)
                return
            }
            if let procHandle = OpenProcess(DWORD(0x0001), false, DWORD(pid)) { // PROCESS_TERMINATE
                _ = TerminateProcess(procHandle, UINT(1))
                _ = CloseHandle(procHandle)
            }
            #else
            let descendants = IntelNPU.descendantPIDs(of: pid)
            let isOwnGroup = getpgid(pid) == pid
            for child in descendants { _ = kill(child, SIGTERM) }
            _ = kill(isOwnGroup ? -pid : pid, SIGTERM)
            let deadline = ProcessInfo.processInfo.systemUptime + 0.3
            while ProcessInfo.processInfo.systemUptime < deadline, kill(pid, 0) == 0 {
                Thread.sleep(forTimeInterval: 0.02)
            }
            let remaining = IntelNPU.descendantPIDs(of: pid)
            for child in Set(descendants + remaining) { _ = kill(child, SIGKILL) }
            if kill(pid, 0) == 0 {
                _ = kill(isOwnGroup ? -pid : pid, SIGKILL)
            }
            #endif
        }

        public func close() {
            #if os(Windows)
            let handle = lock.withLock { () -> HANDLE? in
                let h = jobHandle
                jobHandle = nil
                return h
            }
            if let handle {
                _ = CloseHandle(handle)
            }
            #endif
        }
    }

    #if !os(Windows)
    static func descendantPIDs(of rootPID: Int32, maxDepth: Int = 4) -> [Int32] {
        #if os(Linux)
        guard rootPID > 0, maxDepth > 0 else { return [] }
        var visited: Set<Int32> = [rootPID]
        var frontier: [Int32] = [rootPID]
        var result: [Int32] = []
        let fm = FileManager.default
        for _ in 0..<maxDepth {
            var nextFrontier: [Int32] = []
            for parent in frontier {
                let taskDir = "/proc/\(parent)/task"
                guard let tids = try? fm.contentsOfDirectory(atPath: taskDir) else { continue }
                for tid in tids {
                    guard let text = try? String(contentsOfFile: "\(taskDir)/\(tid)/children", encoding: .utf8) else {
                        continue
                    }
                    for token in text.split(whereSeparator: \.isWhitespace) {
                        if let child = Int32(token), child > 0, visited.insert(child).inserted {
                            result.append(child)
                            nextFrontier.append(child)
                        }
                    }
                }
            }
            if nextFrontier.isEmpty { break }
            frontier = nextFrontier
        }
        return result
        #else
        return []
        #endif
    }
    #endif

    public static func isExecutableRegularFile(atPath path: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    static func hasCurrentReadyStamp(in folder: URL) -> Bool {
        let stampFile = folder.appendingPathComponent(".ready")
        guard let existing = try? String(contentsOf: stampFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return existing == IntelNPUBootstrap.runtimeStamp
    }

    public static func samePath(_ a: URL, _ b: URL) -> Bool {
        func normalize(_ url: URL) -> String {
            var p = url.resolvingSymlinksInPath().standardizedFileURL.path
            while p.count > 1 && (p.hasSuffix("/") || p.hasSuffix("\\")) {
                p.removeLast()
            }
            #if os(Windows)
            return p.lowercased()
            #else
            return p
            #endif
        }
        return normalize(a) == normalize(b)
    }

    /// Removes `$APPDIR` entries from `LD_LIBRARY_PATH` and `PYTHONPATH` (pure helper for Linux AppImage).
    static func stripAppImageEntries(from environment: [String: String]) -> [String: String] {
        guard let rawAppDir = environment["APPDIR"] else { return environment }
        var appDir = rawAppDir
        while appDir.hasSuffix("/") { appDir.removeLast() }
        guard !appDir.isEmpty else { return environment }
        let prefix = appDir + "/"
        var result = environment
        for key in ["LD_LIBRARY_PATH", "PYTHONPATH"] {
            guard let value = result[key] else { continue }
            let kept = value.split(separator: ":", omittingEmptySubsequences: true).filter { entry in
                let s = String(entry)
                return s != appDir && !s.hasPrefix(prefix)
            }
            if kept.isEmpty {
                result.removeValue(forKey: key)
            } else {
                result[key] = kept.joined(separator: ":")
            }
        }
        return result
    }

    /// Returns a subprocess environment safe to pass to Python/`uv`/`tar`/`curl` (strips Linux AppImage `$APPDIR`
    /// `LD_LIBRARY_PATH` and `PYTHONPATH` entries so child processes don't load bundled Ubuntu 22.04 libraries).
    public static func sanitizedSubprocessEnvironment(_ environment: [String: String]) -> [String: String] {
        #if os(Linux)
        return stripAppImageEntries(from: environment)
        #else
        return environment
        #endif
    }

    /// Drains `handle` to EOF without raising ObjC `NSException`, retaining at most `limit` bytes in memory.
    public static func readAllData(from handle: FileHandle, limit: Int) -> Data {
        var collected = Data()
        while true {
            guard let chunk = try? handle.read(upToCount: 65_536), !chunk.isEmpty else { break }
            if collected.count < limit {
                let room = limit - collected.count
                collected.append(chunk.prefix(room))
            }
        }
        return collected
    }

    /// Terminates `process`, escalating to `SIGKILL` (and descendants) on POSIX if it ignores `SIGTERM`.
    public static func forceTerminate(_ process: Process) {
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        #if os(Windows)
        if let procHandle = OpenProcess(DWORD(0x0001), false, DWORD(pid)) {
            _ = TerminateProcess(procHandle, UINT(1))
            _ = CloseHandle(procHandle)
        } else if process.isRunning {
            process.terminate()
        }
        #else
        let descendants = descendantPIDs(of: pid)
        let isOwnGroup = getpgid(pid) == pid
        for child in descendants { _ = kill(child, SIGTERM) }
        _ = kill(isOwnGroup ? -pid : pid, SIGTERM)
        let deadline = ProcessInfo.processInfo.systemUptime + 0.3
        while ProcessInfo.processInfo.systemUptime < deadline, kill(pid, 0) == 0 {
            Thread.sleep(forTimeInterval: 0.02)
        }
        let remaining = descendantPIDs(of: pid)
        for child in Set(descendants + remaining) { _ = kill(child, SIGKILL) }
        if kill(pid, 0) == 0 {
            _ = kill(isOwnGroup ? -pid : pid, SIGKILL)
        }
        #endif
    }

    static func stderrTail(_ data: Data, maxLines: Int = 6) -> String {
        String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(maxLines)
            .joined(separator: " | ")
    }

    struct SendableBox<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }

    private final class LockedDataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()
        func set(_ data: Data) { lock.withLock { storage = data } }
        func get() -> Data { lock.withLock { storage } }
    }

    // MARK: Platform hardware detection

    /// Detects an Intel NPU from Linux sysfs + `/dev/accel` (testable with custom paths and access predicate).
    static func detectLinux(
        sysAccelRoot: URL = URL(fileURLWithPath: "/sys/class/accel"),
        devAccelRoot: URL = URL(fileURLWithPath: "/dev/accel"),
        hasReadWriteAccess: (String) -> Bool = { path in
            #if canImport(Glibc) || canImport(Musl)
            return access(path, R_OK | W_OK) == 0
            #else
            return FileManager.default.isReadableFile(atPath: path)
                && FileManager.default.isWritableFile(atPath: path)
            #endif
        }
    ) -> Device? {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: sysAccelRoot.path) else {
            return nil
        }
        for entry in entries.sorted() {
            let deviceDir = sysAccelRoot.appendingPathComponent(entry).appendingPathComponent("device")
            let vendor = (try? String(contentsOf: deviceDir.appendingPathComponent("vendor"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard vendor == "0x8086" else { continue }
            let uevent = (try? String(contentsOf: deviceDir.appendingPathComponent("uevent"), encoding: .utf8)) ?? ""
            let isIntelVPU = uevent.split(whereSeparator: \.isNewline).contains {
                $0.trimmingCharacters(in: .whitespacesAndNewlines) == "DRIVER=intel_vpu"
            }
            guard isIntelVPU else { continue }
            let devNode = devAccelRoot.appendingPathComponent(entry).path
            guard FileManager.default.fileExists(atPath: devNode), hasReadWriteAccess(devNode) else { continue }
            let deviceID = (try? String(contentsOf: deviceDir.appendingPathComponent("device"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let gen = deviceID.flatMap { generation(forPCIDeviceID: $0) } ?? .generic
            let name = "Intel NPU (\(entry)\(deviceID.map { ", \($0)" } ?? ""))"
            return Device(generation: gen, name: name, pciDeviceID: deviceID)
        }
        return nil
    }

    /// Returns an actionable permission diagnostic when an `intel_vpu` `/dev/accel/*` node exists but is not R/W.
    static func linuxAccessError(
        sysAccelRoot: URL = URL(fileURLWithPath: "/sys/class/accel"),
        devAccelRoot: URL = URL(fileURLWithPath: "/dev/accel"),
        hasReadWriteAccess: (String) -> Bool = { path in
            #if canImport(Glibc) || canImport(Musl)
            return access(path, R_OK | W_OK) == 0
            #else
            return FileManager.default.isReadableFile(atPath: path)
                && FileManager.default.isWritableFile(atPath: path)
            #endif
        }
    ) -> String? {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: sysAccelRoot.path) else {
            return nil
        }
        for entry in entries.sorted() {
            let deviceDir = sysAccelRoot.appendingPathComponent(entry).appendingPathComponent("device")
            let vendor = (try? String(contentsOf: deviceDir.appendingPathComponent("vendor"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard vendor == "0x8086" else { continue }
            let uevent = (try? String(contentsOf: deviceDir.appendingPathComponent("uevent"), encoding: .utf8)) ?? ""
            let isIntelVPU = uevent.split(whereSeparator: \.isNewline).contains {
                $0.trimmingCharacters(in: .whitespacesAndNewlines) == "DRIVER=intel_vpu"
            }
            guard isIntelVPU else { continue }
            let devNode = devAccelRoot.appendingPathComponent(entry).path
            if FileManager.default.fileExists(atPath: devNode), !hasReadWriteAccess(devNode) {
                return "no read/write permission for \(devNode) (add your user to the 'render' group)"
            }
        }
        return nil
    }

    /// Parses a Windows PnP PCI device instance ID (e.g. `PCI\VEN_8086&DEV_643E&SUBSYS_...\...`) into an Intel NPU `Device`.
    static func parseWindowsPCIInstanceID(_ raw: String) -> Device? {
        let upper = raw.uppercased()
        let keyPart: Substring
        if upper.hasPrefix("PCI\\") {
            let afterPCI = upper.dropFirst(4)
            keyPart = afterPCI.split(separator: "\\", maxSplits: 1).first ?? afterPCI
        } else {
            keyPart = Substring(upper)
        }
        guard keyPart.hasPrefix("VEN_8086&DEV_") else { return nil }
        let afterDev = keyPart.dropFirst("VEN_8086&DEV_".count)
        let pciID = String(afterDev.prefix(4))
        guard pciID.count == 4, let gen = generation(forPCIDeviceID: pciID) else { return nil }
        return Device(
            generation: gen,
            name: "Intel NPU (PCI 0x\(pciID.lowercased()))",
            pciDeviceID: "0x\(pciID.lowercased())"
        )
    }

    #if os(Windows)
    private static func detectWindows() -> Device? {
        if let authoritative = detectWindowsPresentDevices() {
            return authoritative
        }
        return detectWindowsRegistryActiveControl()
    }

    /// Queries currently PRESENT and STARTED PCI devices via `cfgmgr32.dll` (`CM_GETIDLIST_FILTER_PRESENT`),
    /// avoiding ghost registry entries from BIOS-disabled, driverless, or migrated hardware.
    /// Returns `nil` only if `cfgmgr32.dll` could not be queried (triggering the registry fallback);
    /// returns `.some(device)` or `.some(nil)` when `cfgmgr32.dll` gave an authoritative answer.
    private static func detectWindowsPresentDevices() -> Device?? {
        typealias GetSizeFn = @convention(c) (UnsafeMutablePointer<ULONG>?, LPCWSTR?, ULONG) -> DWORD
        typealias GetListFn = @convention(c) (LPCWSTR?, UnsafeMutablePointer<WCHAR>?, ULONG, ULONG) -> DWORD
        typealias LocateFn = @convention(c) (UnsafeMutablePointer<DWORD>?, LPCWSTR?, ULONG) -> DWORD
        typealias StatusFn = @convention(c) (UnsafeMutablePointer<ULONG>?, UnsafeMutablePointer<ULONG>?, DWORD, ULONG) -> DWORD

        // LOAD_LIBRARY_SEARCH_SYSTEM32 (0x00000800) prevents DLL search-order hijacking.
        guard let mod = "cfgmgr32.dll".withCString(encodedAs: UTF16.self, { LoadLibraryExW($0, nil, DWORD(0x0000_0800)) }) else {
            return nil
        }
        defer { _ = FreeLibrary(mod) }

        guard let sizeSym = GetProcAddress(mod, "CM_Get_Device_ID_List_SizeW"),
              let listSym = GetProcAddress(mod, "CM_Get_Device_ID_ListW") else {
            return nil
        }
        let getSize = unsafeBitCast(sizeSym, to: GetSizeFn.self)
        let getList = unsafeBitCast(listSym, to: GetListFn.self)
        let locate = GetProcAddress(mod, "CM_Locate_DevNodeW").map { unsafeBitCast($0, to: LocateFn.self) }
        let getStatus = GetProcAddress(mod, "CM_Get_DevNode_Status").map { unsafeBitCast($0, to: StatusFn.self) }

        // CR_SUCCESS = 0, CM_GETIDLIST_FILTER_ENUMERATOR = 0x1, CM_GETIDLIST_FILTER_PRESENT = 0x100
        let flags: ULONG = 0x0000_0101
        let crSuccess: DWORD = 0
        let dnStarted: ULONG = 0x0000_0008
        let dnHasProblem: ULONG = 0x0000_0400

        var charCount: ULONG = 0
        let sizeRC = "PCI".withCString(encodedAs: UTF16.self) { filter in
            getSize(&charCount, filter, flags)
        }
        guard sizeRC == crSuccess else { return nil }
        guard charCount > 1 else { return .some(nil) }

        var buffer = [WCHAR](repeating: 0, count: Int(charCount))
        let listRC = "PCI".withCString(encodedAs: UTF16.self) { filter in
            buffer.withUnsafeMutableBufferPointer { buf in
                getList(filter, buf.baseAddress, charCount, flags)
            }
        }
        guard listRC == crSuccess else { return nil }

        // Parse double-null-terminated UTF-16 multi-string.
        var cursor = 0
        while cursor < buffer.count && buffer[cursor] != 0 {
            var end = cursor
            while end < buffer.count && buffer[end] != 0 { end += 1 }
            let instanceID = String(decoding: buffer[cursor..<end], as: UTF16.self)
            cursor = end + 1

            guard let device = parseWindowsPCIInstanceID(instanceID) else { continue }
            if let locate, let getStatus {
                var devInst: DWORD = 0
                let locRC = instanceID.withCString(encodedAs: UTF16.self) { idPtr in
                    locate(&devInst, idPtr, 0) // CM_LOCATE_DEVNODE_NORMAL
                }
                guard locRC == crSuccess else { continue }
                var status: ULONG = 0
                var problem: ULONG = 0
                guard getStatus(&status, &problem, devInst, 0) == crSuccess else { continue }
                guard (status & dnStarted) != 0 && (status & dnHasProblem) == 0 else { continue }
            }
            return .some(device)
        }
        return .some(nil)
    }

    /// Fallback registry enumeration verifying each matching PCI instance has an active volatile `Control` subkey.
    private static func detectWindowsRegistryActiveControl() -> Device? {
        let subkey = "SYSTEM\\CurrentControlSet\\Enum\\PCI"
        var hKey: HKEY?
        let openStatus = subkey.withCString(encodedAs: UTF16.self) { path in
            RegOpenKeyExW(HKEY_LOCAL_MACHINE, path, 0, REGSAM(0x0002_0019), &hKey) // KEY_READ
        }
        guard openStatus == LSTATUS(ERROR_SUCCESS), let key = hKey else { return nil }
        defer { RegCloseKey(key) }

        var index: DWORD = 0
        var buffer = [WCHAR](repeating: 0, count: 256)
        while true {
            var length = DWORD(buffer.count)
            let status = RegEnumKeyExW(key, index, &buffer, &length, nil, nil, nil, nil)
            if status == LSTATUS(ERROR_NO_MORE_ITEMS) { break }
            index += 1
            guard status == LSTATUS(ERROR_SUCCESS) else { continue }
            let hwID = String(decoding: buffer[..<Int(length)], as: UTF16.self)
            guard let device = parseWindowsPCIInstanceID(hwID) else { continue }
            if hasActiveControlSubkey(parentKey: key, hardwareID: hwID) {
                return device
            }
        }
        return nil
    }

    private static func hasActiveControlSubkey(parentKey: HKEY, hardwareID: String) -> Bool {
        var hwKey: HKEY?
        let rc = hardwareID.withCString(encodedAs: UTF16.self) { name in
            RegOpenKeyExW(parentKey, name, 0, REGSAM(0x0002_0019), &hwKey)
        }
        guard rc == LSTATUS(ERROR_SUCCESS), let openedHwKey = hwKey else { return false }
        defer { RegCloseKey(openedHwKey) }

        var instIndex: DWORD = 0
        var instBuf = [WCHAR](repeating: 0, count: 256)
        while true {
            var instLen = DWORD(instBuf.count)
            let st = RegEnumKeyExW(openedHwKey, instIndex, &instBuf, &instLen, nil, nil, nil, nil)
            if st == LSTATUS(ERROR_NO_MORE_ITEMS) { break }
            instIndex += 1
            guard st == LSTATUS(ERROR_SUCCESS) else { continue }
            let instanceName = String(decoding: instBuf[..<Int(instLen)], as: UTF16.self)
            var controlKey: HKEY?
            let ctrlRC = "\(instanceName)\\Control".withCString(encodedAs: UTF16.self) { path in
                RegOpenKeyExW(openedHwKey, path, 0, REGSAM(0x0002_0019), &controlKey)
            }
            if ctrlRC == LSTATUS(ERROR_SUCCESS), let openedCtrl = controlKey {
                RegCloseKey(openedCtrl)
                return true
            }
        }
        return false
    }
    #endif
}
