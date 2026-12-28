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

    public struct DetectedGPU: Sendable, Equatable {
        public let name: String
        public let pciID: String?
        public let isDiscrete: Bool

        public init(name: String, pciID: String? = nil, isDiscrete: Bool = false) {
            self.name = name
            self.pciID = pciID
            self.isDiscrete = isDiscrete
        }
    }

    public struct ProbeResult: Sendable, Equatable, Decodable {
        public let available: Bool
        public let devices: [String]
        public let npuName: String?
        public let npuArch: String?
        public let openvinoVersion: String?
        public let error: String?
        public let npuAvailable: Bool
        public let gpuAvailable: Bool
        public let gpuDevice: String?
        public let gpuName: String?
        public let gpuArch: String?
        public let gpuType: String?
        public let gpuTotalMemBytes: Int64?
        public let gpuError: String?

        enum CodingKeys: String, CodingKey {
            case available
            case devices
            case npuName = "npu_name"
            case npuArch = "npu_arch"
            case openvinoVersion = "openvino_version"
            case error
            case npuAvailable = "npu_available"
            case gpuAvailable = "gpu_available"
            case gpuDevice = "gpu_device"
            case gpuName = "gpu_name"
            case gpuArch = "gpu_arch"
            case gpuType = "gpu_type"
            case gpuTotalMemBytes = "gpu_total_mem_bytes"
            case gpuError = "gpu_error"
        }

        public init(available: Bool, devices: [String] = [], npuName: String? = nil,
                    npuArch: String? = nil, openvinoVersion: String? = nil, error: String? = nil,
                    npuAvailable: Bool? = nil, gpuAvailable: Bool = false, gpuDevice: String? = nil,
                    gpuName: String? = nil, gpuArch: String? = nil, gpuType: String? = nil,
                    gpuTotalMemBytes: Int64? = nil, gpuError: String? = nil) {
            self.available = available
            self.devices = devices
            self.npuName = npuName
            self.npuArch = npuArch
            self.openvinoVersion = openvinoVersion
            self.error = error
            self.npuAvailable = npuAvailable ?? available
            self.gpuAvailable = gpuAvailable
            self.gpuDevice = gpuDevice
            self.gpuName = gpuName
            self.gpuArch = gpuArch
            self.gpuType = gpuType
            self.gpuTotalMemBytes = gpuTotalMemBytes
            self.gpuError = gpuError
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            available = try c.decode(Bool.self, forKey: .available)
            devices = try c.decodeIfPresent([String].self, forKey: .devices) ?? []
            npuName = try c.decodeIfPresent(String.self, forKey: .npuName)
            npuArch = try c.decodeIfPresent(String.self, forKey: .npuArch)
            openvinoVersion = try c.decodeIfPresent(String.self, forKey: .openvinoVersion)
            error = try c.decodeIfPresent(String.self, forKey: .error)
            // Backwards-compatible fallback when older worker scripts omit `npu_available`/`gpu_available`.
            npuAvailable = try c.decodeIfPresent(Bool.self, forKey: .npuAvailable) ?? available
            gpuAvailable = try c.decodeIfPresent(Bool.self, forKey: .gpuAvailable) ?? false
            gpuDevice = try c.decodeIfPresent(String.self, forKey: .gpuDevice)
            gpuName = try c.decodeIfPresent(String.self, forKey: .gpuName)
            gpuArch = try c.decodeIfPresent(String.self, forKey: .gpuArch)
            gpuType = try c.decodeIfPresent(String.self, forKey: .gpuType)
            gpuTotalMemBytes = try c.decodeIfPresent(Int64.self, forKey: .gpuTotalMemBytes)
            gpuError = try c.decodeIfPresent(String.self, forKey: .gpuError)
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

    /// Detects an Intel GPU (iGPU or discrete Arc dGPU, PCI vendor `0x8086`) usable with OpenVINO on Linux/Windows.
    /// Respects `DIGUP_INTEL_GPU` (`0`/`false`/`off`/`no` disables; `1`/`true`/`on`/`yes`/`arc`/`discrete` or custom name overrides).
    /// Always returns `nil` on macOS.
    public static func detectGPU(environment: [String: String] = ProcessInfo.processInfo.environment) -> DetectedGPU? {
        if let rawOverride = IntelNPUBootstrap.envValue("DIGUP_INTEL_GPU", in: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawOverride.isEmpty {
            let lowered = rawOverride.lowercased()
            switch lowered {
            case "0", "false", "off", "no":
                return nil
            case "1", "true", "on", "yes":
                return DetectedGPU(name: "Intel GPU", pciID: nil, isDiscrete: false)
            case "arc", "discrete", "dgpu":
                return DetectedGPU(name: "Intel Arc GPU", pciID: nil, isDiscrete: true)
            default:
                return DetectedGPU(
                    name: rawOverride,
                    pciID: nil,
                    isDiscrete: isLikelyDiscreteIntelGPUDescription(rawOverride)
                )
            }
        }
        #if os(Linux)
        return detectGPULinux()
        #elseif os(Windows)
        return detectGPUWindows()
        #else
        return nil
        #endif
    }

    /// Returns an actionable permission diagnostic when an Intel GPU DRM render node (`/dev/dri/renderD*`) exists
    /// on Linux but the current user lacks read/write access (e.g., not in the `render` group).
    public static func gpuAccessError(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let override = IntelNPUBootstrap.envValue("DIGUP_INTEL_GPU", in: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["0", "false", "off", "no"].contains(override) {
            return nil
        }
        #if os(Linux)
        return linuxGPUAccessError()
        #else
        return nil
        #endif
    }

    /// Fast hardware-only check for an NVIDIA (`0x10de`) or AMD (`0x1002`) Display-class GPU on Linux/Windows,
    /// without loading Vulkan DLLs/drivers. Always returns `false` on macOS (which uses Metal).
    public static func hasVulkanGPUHardware(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        _ = environment
        #if os(Linux)
        return detectVulkanGPUHardwareLinux()
        #elseif os(Windows)
        return hasVulkanGPUHardwareWindows()
        #else
        return false
        #endif
    }

    /// Where auto-bootstrapped Intel NPU worker files live on this computer (`<appSupport>/npu-worker`).
    public static var installedWorkerDirectory: URL {
        AppPaths.applicationSupport.appendingPathComponent("npu-worker")
    }

    /// Path to the currently running `digup` executable (uses Win32 `GetModuleFileNameW` on Windows so it never
    /// depends on `Bundle.main` initialization quirks).
    public static func currentExecutableURL() -> URL? {
        #if os(Windows)
        var capacity = Int(MAX_PATH)
        while capacity <= 32_768 {
            var buffer = [WCHAR](repeating: 0, count: capacity)
            let written = buffer.withUnsafeMutableBufferPointer { ptr -> DWORD in
                guard let base = ptr.baseAddress else { return 0 }
                return GetModuleFileNameW(nil, base, DWORD(ptr.count))
            }
            if written == 0 { break }
            if Int(written) < capacity - 1 {
                let path = String(decoding: buffer[..<Int(written)], as: UTF16.self)
                if !path.isEmpty {
                    return URL(fileURLWithPath: path)
                }
                break
            }
            capacity *= 2
        }
        #endif
        return Bundle.main.executableURL
    }

    /// True only when the user explicitly opts in to loading `worker/intel-npu` from the current working directory.
    static func allowCWDWorker(environment: [String: String]) -> Bool {
        IntelNPUBootstrap.envValue("DIGUP_NPU_ALLOW_CWD_WORKER", in: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    /// Candidate directories searched for the Intel NPU worker, in priority order.
    static func candidateWorkerDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        currentDirectory: String = FileManager.default.currentDirectoryPath
    ) -> [URL] {
        var candidates: [URL] = []
        if let chosen = IntelNPUBootstrap.envValue("DIGUP_NPU_WORKER_DIR", in: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !chosen.isEmpty {
            candidates.append(URL(fileURLWithPath: chosen))
        }
        if let executable = currentExecutableURL() {
            candidates.append(executable.deletingLastPathComponent().appendingPathComponent("npu-worker"))
        }
        candidates.append(installedWorkerDirectory)
        if allowCWDWorker(environment: environment) {
            candidates.append(URL(fileURLWithPath: currentDirectory)
                .appendingPathComponent("worker/intel-npu"))
        }
        return candidates
    }

    /// Locates the bundled or repo `digup_npu_worker.py` script (even before a Python runtime is installed).
    /// Searches source locations ahead of `installedWorkerDirectory` and skips `excluding` when syncing into a target.
    public static func bundledWorkerScript(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        excluding: URL? = nil
    ) -> URL? {
        bundledWorkerScript(
            environment: environment,
            excluding: excluding,
            currentDirectory: FileManager.default.currentDirectoryPath
        )
    }

    static func bundledWorkerScript(
        environment: [String: String],
        excluding: URL?,
        currentDirectory: String
    ) -> URL? {
        var sources: [URL] = []
        if let chosen = IntelNPUBootstrap.envValue("DIGUP_NPU_WORKER_DIR", in: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !chosen.isEmpty {
            sources.append(URL(fileURLWithPath: chosen))
        }
        if let executable = currentExecutableURL() {
            sources.append(executable.deletingLastPathComponent().appendingPathComponent("npu-worker"))
        }
        sources.append(installedWorkerDirectory)
        if allowCWDWorker(environment: environment) {
            sources.append(URL(fileURLWithPath: currentDirectory)
                .appendingPathComponent("worker/intel-npu"))
        }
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

    /// Resolves the `digup_npu_worker.py` script to execute for `folder`.
    /// When `folder` is the managed `installedWorkerDirectory` (or `managedDirectory` in tests) and a bundled
    /// script exists alongside `digup` (or via `DIGUP_NPU_WORKER_DIR`), best-effort syncs it into `folder` (unless
    /// `allowSync` is `false`, e.g. read-only `digup doctor`) and executes the bundled script directly so a stale
    /// or locked copy in `<appSupport>/npu-worker` can never run.
    public static func resolveWorkerScript(
        in folder: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        managedDirectory: URL = installedWorkerDirectory,
        allowSync: Bool = true
    ) -> URL? {
        if samePath(folder, managedDirectory),
           let bundled = bundledWorkerScript(environment: environment, excluding: folder) {
            if allowSync && scriptSyncNeeded(in: folder, environment: environment) {
                do {
                    try IntelNPUBootstrap.syncWorkerScriptLocked(into: folder, environment: environment)
                } catch {
                    let msg = "[intel-npu] warning: failed to sync worker script into \(folder.path): \(error); running bundled script \(bundled.path)\n"
                    try? FileHandle.standardError.write(contentsOf: Data(msg.utf8))
                }
            }
            return bundled
        }
        let local = folder.appendingPathComponent("digup_npu_worker.py")
        return FileManager.default.fileExists(atPath: local.path) ? local : nil
    }

    /// Where the OpenVINO Intel NPU worker (`digup_npu_worker.py`) lives.
    /// Prefers a directory that already has BOTH `digup_npu_worker.py` (or a bundled script for the managed dir)
    /// and an executable Python runtime, so an auto-bootstrapped runtime in `<appSupport>/npu-worker` is chosen
    /// ahead of a script-only `<exe>/npu-worker`.
    /// Requires `.ready == IntelNPUBootstrap.runtimeStamp` before accepting `installedWorkerDirectory`.
    public static func workerDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let candidates = candidateWorkerDirectories(environment: environment)
        let managed = installedWorkerDirectory
        func isAcceptableManaged(_ folder: URL) -> Bool {
            !samePath(folder, managed) || hasCurrentReadyStamp(in: folder)
        }
        func hasScript(_ folder: URL) -> Bool {
            let script = folder.appendingPathComponent("digup_npu_worker.py")
            if FileManager.default.fileExists(atPath: script.path) { return true }
            return samePath(folder, managed) && bundledWorkerScript(environment: environment, excluding: folder) != nil
        }
        for folder in candidates {
            guard isAcceptableManaged(folder) else { continue }
            if hasScript(folder),
               pythonExecutable(in: folder, environment: environment) != nil {
                return folder
            }
        }
        for folder in candidates {
            guard isAcceptableManaged(folder) else { continue }
            if hasScript(folder) {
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

    /// Inspects `openvino-npu-cache` inside `indexFolder` and returns which stages have compiled cache artifacts
    /// for `device` (default `"NPU"`) plus total regular-file bytes in those stage directories.
    ///
    /// For GPU targets (`device` starting with `"GPU"`), accepts `.blob` OR `.cl_cache` files and matches both
    /// unnumbered (`GPU`) and numbered (`GPU_0`, `GPU_1`, …) folders when `device` does not specify an index.
    /// For `"NPU"`, preserves `.blob`-strict validation while also recognizing numbered (`NPU_0`, …) folders.
    public static func cachedStages(in indexFolder: URL, device: String = "NPU") -> (stages: [String], bytes: Int64) {
        let root = cacheDirectory(in: indexFolder)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: root.path) else {
            return ([], 0)
        }
        let rev12 = String(ModelFiles.IntelNPU.revision.prefix(12))
        let trimmedDevice = device.trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitizedDevice = String(trimmedDevice.map { ($0.isASCII && ($0.isLetter || $0.isNumber)) ? $0 : "_" })
        let isGPU = trimmedDevice.uppercased().hasPrefix("GPU")
        let allowNumberedSuffix = !sanitizedDevice.contains("_")
        let expectedStageSet = Set(expectedCacheStages)
        let revPrefix = "\(rev12)-"

        func matchesDevice(_ entryDevice: Substring) -> Bool {
            if entryDevice == sanitizedDevice { return true }
            guard allowNumberedSuffix else { return false }
            let numberedPrefix = "\(sanitizedDevice)_"
            guard entryDevice.hasPrefix(numberedPrefix) else { return false }
            let suffix = entryDevice.dropFirst(numberedPrefix.count)
            return !suffix.isEmpty && suffix.allSatisfy { $0.isASCII && $0.isNumber }
        }

        var found = Set<String>()
        var totalBytes: Int64 = 0
        for entry in entries {
            guard entry.hasPrefix(revPrefix) else { continue }
            let remainder = entry.dropFirst(revPrefix.count)
            guard let dashIndex = remainder.firstIndex(of: "-") else { continue }
            let entryDevice = remainder[..<dashIndex]
            let stage = String(remainder[remainder.index(after: dashIndex)...])
            guard expectedStageSet.contains(stage), matchesDevice(entryDevice) else { continue }

            let dir = root.appendingPathComponent(entry)
            guard let files = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            var hasArtifact = false
            for file in files {
                let fileURL = dir.appendingPathComponent(file)
                guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                      (attrs[.type] as? FileAttributeType) == .typeRegular,
                      let size = (attrs[.size] as? NSNumber)?.int64Value else { continue }
                totalBytes += size
                if size > 0 {
                    let lowerFile = file.lowercased()
                    if isGPU {
                        if lowerFile.hasSuffix(".blob") || lowerFile.hasSuffix(".cl_cache") {
                            hasArtifact = true
                        }
                    } else if lowerFile.hasSuffix(".blob") {
                        hasArtifact = true
                    }
                }
            }
            if hasArtifact {
                found.insert(stage)
            }
        }
        return (expectedCacheStages.filter { found.contains($0) }, totalBytes)
    }

    /// Probes the OpenVINO worker (`--probe`) to verify Intel NPU and/or Intel GPU availability, bounded by `timeout`.
    /// When `device` is provided (e.g. `"AUTO"`, `"GPU"`, `"NPU"`), passes `--device <device>` to the worker.
    public static func probe(workerDir: URL? = nil,
                             environment: [String: String] = ProcessInfo.processInfo.environment,
                             timeout: TimeInterval = 30,
                             device: String? = nil,
                             allowSync: Bool = true) -> ProbeResult {
        guard let folder = workerDir ?? workerDirectory(environment: environment) else {
            return ProbeResult(available: false, error: "Intel NPU worker directory not found")
        }
        guard let python = pythonExecutable(in: folder, environment: environment) else {
            return ProbeResult(available: false, error: "Intel NPU worker Python environment missing in \(folder.path)")
        }
        guard let script = resolveWorkerScript(in: folder, environment: environment, allowSync: allowSync) else {
            return ProbeResult(available: false, error: "missing \(folder.appendingPathComponent("digup_npu_worker.py").path)")
        }

        let process = Process()
        process.executableURL = python
        var args = ["-I", "-u", script.path, "--probe"]
        let requestedDevice = device?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let requestedDevice, !requestedDevice.isEmpty {
            args += ["--device", requestedDevice]
        }
        process.arguments = args
        process.environment = sanitizedSubprocessEnvironment(environment)
        let stdout = Pipe()
        let stderr = Pipe()
        #if os(Windows)
        // Use an immediately-closed anonymous pipe instead of `FileHandle.nullDevice`: on Windows,
        // `FileHandle.nullDevice` is non-inheritable and triggers `uv-trampoline` stdin inheritance warnings.
        let stdinPipe = Pipe()
        process.standardInput = stdinPipe
        #else
        process.standardInput = FileHandle.nullDevice
        #endif
        process.standardOutput = stdout
        process.standardError = stderr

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
            return ProbeResult(available: false, error: "can't run Intel NPU probe: \(error)")
        }
        #if os(Windows)
        try? stdinPipe.fileHandleForWriting.close()
        #endif

        let job = ProcessJob(pid: process.processIdentifier)
        defer { job.close() }

        let outBox = LockedDataBox()
        let errBox = LockedDataBox()
        let decodedBox = LockedProbeBox()
        let readGroup = DispatchGroup()
        let exited = DispatchSemaphore(value: 0)
        let wake = DispatchSemaphore(value: 0)
        let outReader = SendableBox(stdout.fileHandleForReading)
        let errReader = SendableBox(stderr.fileHandleForReading)
        let procBox = SendableBox(process)

        @Sendable func decodeProbeJSON(from data: Data) -> ProbeResult? {
            let lines = String(decoding: data, as: UTF8.self)
                .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
                .reversed()
            for rawLine in lines {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("{"),
                   let decoded = try? JSONDecoder().decode(ProbeResult.self, from: Data(line.utf8)) {
                    return decoded
                }
            }
            return nil
        }

        readGroup.enter()
        Thread.detachNewThread {
            defer {
                try? outReader.value.close()
                readGroup.leave()
            }
            var collected = Data()
            var signaled = false
            while true {
                let chunk = Self.readChunk(from: outReader.value)
                if chunk.isEmpty { break }
                if collected.count < (1 << 20) {
                    let room = (1 << 20) - collected.count
                    collected.append(chunk.prefix(room))
                    outBox.set(collected)
                    if !signaled,
                       collected.contains(0x0A),
                       let decoded = decodeProbeJSON(from: collected) {
                        signaled = true
                        decodedBox.set(decoded)
                        wake.signal()
                    }
                }
            }
            outBox.set(collected)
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
            wake.signal()
        }

        let clampedTimeout = max(0.1, timeout)
        let deadline = DispatchTime.now() + clampedTimeout
        var processExited = false
        var timedOut = false
        while true {
            if exited.wait(timeout: .now()) == .success {
                processExited = true
                break
            }
            if decodedBox.get() != nil {
                // Valid JSON probe reply arrived; allow brief graceful exit, then terminate if OpenVINO
                // hangs in driver/OpenCL teardown during interpreter shutdown.
                if exited.wait(timeout: .now() + 2.0) == .success {
                    processExited = true
                } else {
                    job.terminate()
                    _ = exited.wait(timeout: .now() + 2.0)
                }
                break
            }
            if wake.wait(timeout: deadline) == .timedOut {
                if exited.wait(timeout: .now()) == .success {
                    processExited = true
                } else if decodedBox.get() == nil {
                    timedOut = true
                    job.terminate()
                    _ = exited.wait(timeout: .now() + 2.0)
                }
                break
            }
        }
        _ = readGroup.wait(timeout: .now() + 2.0)

        let errTail = Self.stderrTail(errBox.get())
        let resolvedDecoded = decodedBox.get() ?? decodeProbeJSON(from: outBox.get())
        if let decoded = resolvedDecoded {
            #if os(Linux)
            var topError = decoded.error
            var gpuError = decoded.gpuError
            var modified = false
            if !decoded.npuAvailable, let permHint = Self.linuxAccessError() {
                if topError?.contains(permHint) != true {
                    topError = topError.map { "\($0) (\(permHint))" } ?? permHint
                    modified = true
                }
            }
            if !decoded.gpuAvailable, let gpuPermHint = Self.linuxGPUAccessError() {
                if gpuError?.contains(gpuPermHint) != true {
                    gpuError = gpuError.map { "\($0) (\(gpuPermHint))" } ?? gpuPermHint
                    modified = true
                }
                if requestedDevice?.uppercased().hasPrefix("GPU") == true,
                   !decoded.available,
                   topError?.contains(gpuPermHint) != true {
                    topError = topError.map { "\($0) (\(gpuPermHint))" } ?? gpuPermHint
                    modified = true
                }
            }
            if modified {
                return ProbeResult(
                    available: decoded.available,
                    devices: decoded.devices,
                    npuName: decoded.npuName,
                    npuArch: decoded.npuArch,
                    openvinoVersion: decoded.openvinoVersion,
                    error: topError,
                    npuAvailable: decoded.npuAvailable,
                    gpuAvailable: decoded.gpuAvailable,
                    gpuDevice: decoded.gpuDevice,
                    gpuName: decoded.gpuName,
                    gpuArch: decoded.gpuArch,
                    gpuType: decoded.gpuType,
                    gpuTotalMemBytes: decoded.gpuTotalMemBytes,
                    gpuError: gpuError
                )
            }
            #endif
            return decoded
        }

        if timedOut && !processExited {
            let suffix = errTail.isEmpty ? "" : ": \(errTail)"
            return ProbeResult(
                available: false,
                error: "Intel NPU probe timed out after \(Int(clampedTimeout.rounded()))s\(suffix)"
            )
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
            guard pid > 0 else { return }
            guard let job = CreateJobObjectW(nil, nil) else {
                let err = GetLastError()
                let msg = "[process-job] warning: CreateJobObjectW failed for pid \(pid) (Win32 error \(err))\n"
                try? FileHandle.standardError.write(contentsOf: Data(msg.utf8))
                return
            }
            var info = JOBOBJECT_EXTENDED_LIMIT_INFORMATION()
            info.BasicLimitInformation.LimitFlags = DWORD(0x0000_2000) // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            let configured = SetInformationJobObject(
                job,
                JobObjectExtendedLimitInformation,
                &info,
                DWORD(MemoryLayout<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>.size)
            )
            guard configured else {
                let err = GetLastError()
                let msg = "[process-job] warning: SetInformationJobObject failed for pid \(pid) (Win32 error \(err))\n"
                try? FileHandle.standardError.write(contentsOf: Data(msg.utf8))
                _ = CloseHandle(job)
                return
            }
            let access: DWORD = 0x0100 | 0x0001 // PROCESS_SET_QUOTA | PROCESS_TERMINATE
            guard let procHandle = OpenProcess(access, false, DWORD(pid)) else {
                let err = GetLastError()
                if err != DWORD(ERROR_INVALID_PARAMETER) {
                    let msg = "[process-job] warning: OpenProcess failed for pid \(pid) (Win32 error \(err))\n"
                    try? FileHandle.standardError.write(contentsOf: Data(msg.utf8))
                }
                _ = CloseHandle(job)
                return
            }
            let assigned = AssignProcessToJobObject(job, procHandle)
            let assignErr = assigned ? 0 : GetLastError()
            _ = CloseHandle(procHandle)
            guard assigned else {
                let msg = "[process-job] warning: AssignProcessToJobObject failed for pid \(pid) (Win32 error \(assignErr))\n"
                try? FileHandle.standardError.write(contentsOf: Data(msg.utf8))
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
            let rootPID = DWORD(pid)
            // Snapshot descendants before terminating the root so processes spawned by a uv trampoline
            // prior to AssignProcessToJobObject completing cannot escape as orphans.
            let descendants = IntelNPU.windowsDescendantPIDs(of: rootPID)
            let handle = lock.withLock { () -> HANDLE? in
                let h = jobHandle
                jobHandle = nil
                return h
            }
            if let handle {
                _ = TerminateJobObject(handle, UINT(1))
                _ = CloseHandle(handle)
            } else if let procHandle = OpenProcess(DWORD(0x0001), false, rootPID) { // PROCESS_TERMINATE
                _ = TerminateProcess(procHandle, UINT(1))
                _ = CloseHandle(procHandle)
            }
            for child in descendants {
                if let procHandle = OpenProcess(DWORD(0x0001), false, child) { // PROCESS_TERMINATE
                    _ = TerminateProcess(procHandle, UINT(1))
                    _ = CloseHandle(procHandle)
                }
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

    #if os(Windows)
    static func windowsDescendantPIDs(of rootPID: DWORD, maxDepth: Int = 4) -> [DWORD] {
        guard rootPID > 0, maxDepth > 0 else { return [] }
        typealias CreateSnapshotFn = @convention(c) (DWORD, DWORD) -> HANDLE?
        typealias ProcessWalkFn = @convention(c) (HANDLE, UnsafeMutableRawPointer) -> Int32
        guard let kernel32 = "kernel32.dll".withCString(encodedAs: UTF16.self, { GetModuleHandleW($0) }),
              let snapSym = GetProcAddress(kernel32, "CreateToolhelp32Snapshot"),
              let firstSym = GetProcAddress(kernel32, "Process32FirstW"),
              let nextSym = GetProcAddress(kernel32, "Process32NextW") else {
            return []
        }
        let createSnapshot = unsafeBitCast(snapSym, to: CreateSnapshotFn.self)
        let processFirst = unsafeBitCast(firstSym, to: ProcessWalkFn.self)
        let processNext = unsafeBitCast(nextSym, to: ProcessWalkFn.self)

        guard let snapshot = createSnapshot(DWORD(0x0000_0002), 0), // TH32CS_SNAPPROCESS
              snapshot != INVALID_HANDLE_VALUE else {
            return []
        }
        defer { _ = CloseHandle(snapshot) }

        // PROCESSENTRY32W binary layout (TlHelp32.h):
        // x64/arm64 (8-byte ULONG_PTR): size = 568, th32ProcessID @ 8, th32ParentProcessID @ 32.
        // x86 (4-byte ULONG_PTR):       size = 556, th32ProcessID @ 8, th32ParentProcessID @ 24.
        let is64Bit = MemoryLayout<ULONG_PTR>.size == 8
        let entrySize = is64Bit ? 568 : 556
        let parentOffset = is64Bit ? 32 : 24
        let raw = UnsafeMutableRawPointer.allocate(byteCount: entrySize, alignment: 8)
        defer { raw.deallocate() }
        _ = raw.initializeMemory(as: UInt8.self, repeating: 0, count: entrySize)
        raw.storeBytes(of: DWORD(entrySize), toByteOffset: 0, as: DWORD.self)

        var childrenByParent: [DWORD: [DWORD]] = [:]
        if processFirst(snapshot, raw) != 0 {
            repeat {
                let child = raw.load(fromByteOffset: 8, as: DWORD.self)
                let parent = raw.load(fromByteOffset: parentOffset, as: DWORD.self)
                if child > 0, parent > 0, child != parent {
                    childrenByParent[parent, default: []].append(child)
                }
            } while processNext(snapshot, raw) != 0
        }

        var visited: Set<DWORD> = [rootPID, GetCurrentProcessId()]
        var frontier: [DWORD] = [rootPID]
        var result: [DWORD] = []
        for _ in 0..<maxDepth {
            var nextFrontier: [DWORD] = []
            for parent in frontier {
                for child in childrenByParent[parent] ?? [] {
                    if visited.insert(child).inserted {
                        result.append(child)
                        nextFrontier.append(child)
                    }
                }
            }
            if nextFrontier.isEmpty { break }
            frontier = nextFrontier
        }
        return result
    }
    #else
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

    static func normalizePathForComparison(_ raw: String, isWindows: Bool = {
        #if os(Windows)
        return true
        #else
        return false
        #endif
    }()) -> String {
        var p = raw
        if isWindows {
            p = p.replacingOccurrences(of: "\\", with: "/")
            if p.hasPrefix("//?/UNC/") || p.hasPrefix("//?/unc/") {
                p = "//" + p.dropFirst(8)
            } else if p.hasPrefix("//?/") || p.hasPrefix("//./") {
                p = String(p.dropFirst(4))
            }
            if p.count >= 3, p.first == "/" {
                let drive = p[p.index(after: p.startIndex)]
                let colon = p[p.index(p.startIndex, offsetBy: 2)]
                if drive.isASCII && drive.isLetter && colon == ":" {
                    p.removeFirst()
                }
            }
            while p.count > 1 && p.hasSuffix("/") {
                if p.count == 3,
                   let first = p.first, first.isASCII && first.isLetter,
                   p[p.index(after: p.startIndex)] == ":" {
                    break
                }
                p.removeLast()
            }
            return p.lowercased()
        }
        while p.count > 1 && p.hasSuffix("/") {
            p.removeLast()
        }
        return p
    }

    public static func samePath(_ a: URL, _ b: URL) -> Bool {
        let normA = normalizePathForComparison(a.resolvingSymlinksInPath().standardizedFileURL.path)
        let normB = normalizePathForComparison(b.resolvingSymlinksInPath().standardizedFileURL.path)
        return normA == normB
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

    /// Reads a single available chunk from `handle`, returning empty `Data` on EOF.
    /// Avoids `FileHandle.read(upToCount: N)` because `swift-corelibs-foundation` loops until N bytes or EOF,
    /// which blocks incremental single-line JSON replies when a child lingers during driver teardown.
    static func readChunk(from handle: FileHandle) -> Data {
        #if os(Windows)
        return handle.availableData
        #else
        let fd = handle.fileDescriptor
        var raw = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = raw.withUnsafeMutableBytes { buf -> Int in
                guard let base = buf.baseAddress else { return 0 }
                return read(fd, base, buf.count)
            }
            if n > 0 { return Data(raw[..<n]) }
            if n < 0 && errno == EINTR { continue }
            return Data()
        }
        #endif
    }

    /// Drains `handle` to EOF without raising ObjC `NSException`, retaining at most `limit` bytes in memory.
    public static func readAllData(from handle: FileHandle, limit: Int) -> Data {
        var collected = Data()
        while true {
            let chunk = readChunk(from: handle)
            if chunk.isEmpty { break }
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

    private final class LockedProbeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: ProbeResult?
        func set(_ value: ProbeResult) { lock.withLock { storage = value } }
        func get() -> ProbeResult? { lock.withLock { storage } }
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

    private static func defaultHasReadWriteAccess(_ path: String) -> Bool {
        #if canImport(Glibc) || canImport(Musl)
        return access(path, R_OK | W_OK) == 0
        #else
        return FileManager.default.isReadableFile(atPath: path)
            && FileManager.default.isWritableFile(atPath: path)
        #endif
    }

    /// Returns `false` for root-complex integrated Intel GPUs at `xxxx:00:02.x`, and `true` for discrete PCIe GPUs.
    static func isLinuxDiscretePCIAddress(_ bdf: String) -> Bool {
        guard let parsed = VulkanDeviceFilter.parsePCIBusAddress(bdf) else { return false }
        return !(parsed.bus == 0 && parsed.device == 2)
    }

    /// Detects an Intel GPU (iGPU or Arc dGPU) from Linux sysfs `/sys/bus/pci/devices` + R/W `/dev/dri/renderD*`.
    /// Prefers discrete Intel Arc GPUs over integrated Intel GPUs when both are present.
    static func detectGPULinux(
        sysPCIRoot: URL = URL(fileURLWithPath: "/sys/bus/pci/devices"),
        devDRIRoot: URL = URL(fileURLWithPath: "/dev/dri"),
        hasReadWriteAccess: (String) -> Bool = defaultHasReadWriteAccess
    ) -> DetectedGPU? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: sysPCIRoot.path) else {
            return nil
        }
        var integratedCandidate: DetectedGPU?
        for bdf in entries.sorted() {
            let deviceDir = sysPCIRoot.appendingPathComponent(bdf)
            let vendor = (try? String(contentsOf: deviceDir.appendingPathComponent("vendor"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard vendor == "0x8086" else { continue }
            let pciClass = (try? String(contentsOf: deviceDir.appendingPathComponent("class"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            guard pciClass.hasPrefix("0x03") else { continue }

            let drmDir = deviceDir.appendingPathComponent("drm")
            guard let drmEntries = try? fm.contentsOfDirectory(atPath: drmDir.path) else { continue }
            let renderNodes = drmEntries.filter { $0.hasPrefix("renderD") }.sorted()
            var hasAccessibleNode = false
            for node in renderNodes {
                let devNode = devDRIRoot.appendingPathComponent(node).path
                if fm.fileExists(atPath: devNode), hasReadWriteAccess(devNode) {
                    hasAccessibleNode = true
                    break
                }
            }
            guard hasAccessibleNode else { continue }

            let deviceID = (try? String(contentsOf: deviceDir.appendingPathComponent("device"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let discrete = isLinuxDiscretePCIAddress(bdf)
            let name = "Intel GPU (\(bdf)\(deviceID.map { ", \($0)" } ?? ""))"
            let detected = DetectedGPU(name: name, pciID: deviceID, isDiscrete: discrete)
            if discrete {
                return detected
            }
            if integratedCandidate == nil {
                integratedCandidate = detected
            }
        }
        return integratedCandidate
    }

    /// Returns an actionable permission diagnostic when an Intel GPU `/dev/dri/renderD*` node exists on Linux
    /// without R/W permissions (and no other Intel GPU render node is accessible).
    static func linuxGPUAccessError(
        sysPCIRoot: URL = URL(fileURLWithPath: "/sys/bus/pci/devices"),
        devDRIRoot: URL = URL(fileURLWithPath: "/dev/dri"),
        hasReadWriteAccess: (String) -> Bool = defaultHasReadWriteAccess
    ) -> String? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: sysPCIRoot.path) else {
            return nil
        }
        var firstDeniedNode: String?
        for bdf in entries.sorted() {
            let deviceDir = sysPCIRoot.appendingPathComponent(bdf)
            let vendor = (try? String(contentsOf: deviceDir.appendingPathComponent("vendor"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard vendor == "0x8086" else { continue }
            let pciClass = (try? String(contentsOf: deviceDir.appendingPathComponent("class"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            guard pciClass.hasPrefix("0x03") else { continue }

            let drmDir = deviceDir.appendingPathComponent("drm")
            guard let drmEntries = try? fm.contentsOfDirectory(atPath: drmDir.path) else { continue }
            for node in drmEntries.filter({ $0.hasPrefix("renderD") }).sorted() {
                let devNode = devDRIRoot.appendingPathComponent(node).path
                guard fm.fileExists(atPath: devNode) else { continue }
                if hasReadWriteAccess(devNode) {
                    return nil
                }
                if firstDeniedNode == nil {
                    firstDeniedNode = devNode
                }
            }
        }
        return firstDeniedNode.map { "no read/write permission for \($0) (add your user to the 'render' group)" }
    }

    /// Detects an NVIDIA (`0x10de`) or AMD (`0x1002`) Display-class PCI device from Linux `/sys/bus/pci/devices`.
    static func detectVulkanGPUHardwareLinux(
        sysPCIRoot: URL = URL(fileURLWithPath: "/sys/bus/pci/devices")
    ) -> Bool {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: sysPCIRoot.path) else {
            return false
        }
        for bdf in entries.sorted() {
            let deviceDir = sysPCIRoot.appendingPathComponent(bdf)
            let vendor = (try? String(contentsOf: deviceDir.appendingPathComponent("vendor"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard vendor == "0x10de" || vendor == "0x1002" else { continue }
            let pciClass = (try? String(contentsOf: deviceDir.appendingPathComponent("class"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if pciClass.hasPrefix("0x03") {
                return true
            }
        }
        return false
    }

    /// Parses a Windows PnP PCI device/hardware ID (e.g. `PCI\VEN_8086&DEV_7D55&SUBSYS_...\...`) into lowercase
    /// 4-hex-digit `(vendor, device)` strings.
    static func parseWindowsPCIVendorAndDevice(_ raw: String) -> (vendor: String, device: String)? {
        let upper = raw.uppercased()
        let keyPart: Substring
        if upper.hasPrefix("PCI\\") {
            let afterPCI = upper.dropFirst(4)
            keyPart = afterPCI.split(separator: "\\", maxSplits: 1).first ?? afterPCI
        } else {
            keyPart = Substring(upper)
        }
        var vendor: String?
        var device: String?
        for token in keyPart.split(separator: "&") {
            if token.hasPrefix("VEN_"), token.count >= 8 {
                let hex = String(token.dropFirst(4).prefix(4)).lowercased()
                if hex.count == 4 && hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
                    vendor = hex
                }
            } else if token.hasPrefix("DEV_"), token.count >= 8 {
                let hex = String(token.dropFirst(4).prefix(4)).lowercased()
                if hex.count == 4 && hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
                    device = hex
                }
            }
        }
        guard let vendor, let device else { return nil }
        return (vendor, device)
    }

    /// Strips Windows INF indirect resource prefixes (`@oem12.inf,%desc%;Intel(R) Arc(TM) Graphics`) from `DeviceDesc`.
    static func cleanWindowsDeviceDescription(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("@"), let semi = trimmed.lastIndex(of: ";") {
            let suffix = trimmed[trimmed.index(after: semi)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !suffix.isEmpty { return suffix }
        }
        return trimmed
    }

    /// Best-effort discrete Intel Arc/Flex GPU classifier from a display description when bus coordinates are absent.
    static func isLikelyDiscreteIntelGPUDescription(_ description: String) -> Bool {
        let lower = description.lowercased()
        let discreteMarkers = [
            "discrete", "dgpu",
            "arc(tm) a", "arc(tm) b", "arc a3", "arc a5", "arc a7", "arc b5", "arc b7",
            "arc(tm) pro a", "arc(tm) pro b", "arc pro a", "arc pro b",
            "data center gpu flex",
        ]
        return discreteMarkers.contains { lower.contains($0) }
    }

    /// Builds a `(bus, device, function)` -> `"0x<vendor>"` lookup map from Windows Display-class PCI entries.
    /// Drops any colliding key if two different vendors share the same `(bus & 0xFF, device, function)` across domains.
    static func buildWindowsPCIVendorLookup(
        entries: [(bus: UInt32, device: UInt32, function: UInt32, vendor: String)]
    ) -> [String: String] {
        var map: [String: String] = [:]
        var ambiguous = Set<String>()
        for entry in entries {
            let hex = entry.vendor.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "0x", with: "")
            guard hex.count == 4, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { continue }
            let normalizedVendor = "0x\(hex)"
            let key = String(format: "%02x:%02x.%x", entry.bus & 0xFF, entry.device & 0xFF, entry.function & 0xF)
            if ambiguous.contains(key) { continue }
            if let existing = map[key], existing != normalizedVendor {
                map.removeValue(forKey: key)
                ambiguous.insert(key)
            } else {
                map[key] = normalizedVendor
            }
        }
        return map
    }

    /// Parses a Windows PnP PCI device instance ID (e.g. `PCI\VEN_8086&DEV_643E&SUBSYS_...\...`) into an Intel NPU `Device`.
    static func parseWindowsPCIInstanceID(_ raw: String) -> Device? {
        guard let parsed = parseWindowsPCIVendorAndDevice(raw), parsed.vendor == "8086" else { return nil }
        guard let gen = generation(forPCIDeviceID: parsed.device) else { return nil }
        return Device(
            generation: gen,
            name: "Intel NPU (PCI 0x\(parsed.device))",
            pciDeviceID: "0x\(parsed.device)"
        )
    }

    #if os(Windows)
    private static let displayClassGUID = "{4d36e968-e325-11ce-bfc1-08002be10318}"

    private struct WindowsDisplayDevice {
        let vendor: String
        let device: String
        let service: String?
        let description: String?
        let bus: UInt32?
        let address: UInt32?
    }

    /// Enumerates currently PRESENT and STARTED Windows Display-class PCI devices via `cfgmgr32.dll`.
    /// Returns `nil` only when `cfgmgr32.dll` cannot be queried (triggering the registry fallback).
    private static func enumerateWindowsDisplayDevices() -> [WindowsDisplayDevice]? {
        typealias GetSizeFn = @convention(c) (UnsafeMutablePointer<ULONG>?, LPCWSTR?, ULONG) -> DWORD
        typealias GetListFn = @convention(c) (LPCWSTR?, UnsafeMutablePointer<WCHAR>?, ULONG, ULONG) -> DWORD
        typealias LocateFn = @convention(c) (UnsafeMutablePointer<DWORD>?, LPCWSTR?, ULONG) -> DWORD
        typealias StatusFn = @convention(c) (UnsafeMutablePointer<ULONG>?, UnsafeMutablePointer<ULONG>?, DWORD, ULONG) -> DWORD
        typealias GetPropFn = @convention(c) (
            DWORD, ULONG, UnsafeMutablePointer<ULONG>?, UnsafeMutableRawPointer?, UnsafeMutablePointer<ULONG>?, ULONG
        ) -> DWORD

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
        let getProp = GetProcAddress(mod, "CM_Get_DevNode_Registry_PropertyW").map { unsafeBitCast($0, to: GetPropFn.self) }

        // CR_SUCCESS = 0, CM_GETIDLIST_FILTER_CLASS = 0x200, CM_GETIDLIST_FILTER_PRESENT = 0x100
        let flags: ULONG = 0x0000_0300
        let crSuccess: DWORD = 0
        let dnStarted: ULONG = 0x0000_0008
        let dnHasProblem: ULONG = 0x0000_0400
        let cmDrpDeviceDesc: ULONG = 0x0000_0001
        let cmDrpService: ULONG = 0x0000_0005
        let cmDrpBusNumber: ULONG = 0x0000_0016
        let cmDrpAddress: ULONG = 0x0000_001D

        var charCount: ULONG = 0
        let sizeRC = displayClassGUID.withCString(encodedAs: UTF16.self) { filter in
            getSize(&charCount, filter, flags)
        }
        guard sizeRC == crSuccess else { return nil }
        guard charCount > 1 else { return [] }

        var buffer = [WCHAR](repeating: 0, count: Int(charCount))
        let listRC = displayClassGUID.withCString(encodedAs: UTF16.self) { filter in
            buffer.withUnsafeMutableBufferPointer { buf in
                getList(filter, buf.baseAddress, charCount, flags)
            }
        }
        guard listRC == crSuccess else { return nil }

        func readStringProperty(_ devInst: DWORD, property: ULONG) -> String? {
            guard let getProp else { return nil }
            var regType: ULONG = 0
            var byteLen = ULONG(512 * MemoryLayout<WCHAR>.stride)
            var buf = [WCHAR](repeating: 0, count: 512)
            let rc = buf.withUnsafeMutableBytes { raw in
                getProp(devInst, property, &regType, raw.baseAddress, &byteLen, 0)
            }
            guard rc == crSuccess, byteLen >= ULONG(MemoryLayout<WCHAR>.stride) else { return nil }
            let maxUnits = min(Int(byteLen) / MemoryLayout<WCHAR>.stride, buf.count)
            var end = 0
            while end < maxUnits && buf[end] != 0 { end += 1 }
            guard end > 0 else { return nil }
            return String(decoding: buf[..<end], as: UTF16.self)
        }

        func readDWORDProperty(_ devInst: DWORD, property: ULONG) -> UInt32? {
            guard let getProp else { return nil }
            var regType: ULONG = 0
            var value: DWORD = 0
            var byteLen = ULONG(MemoryLayout<DWORD>.size)
            let rc = withUnsafeMutableBytes(of: &value) { raw in
                getProp(devInst, property, &regType, raw.baseAddress, &byteLen, 0)
            }
            guard rc == crSuccess, byteLen == ULONG(MemoryLayout<DWORD>.size) else { return nil }
            return UInt32(value)
        }

        var devices: [WindowsDisplayDevice] = []
        var cursor = 0
        while cursor < buffer.count && buffer[cursor] != 0 {
            var end = cursor
            while end < buffer.count && buffer[end] != 0 { end += 1 }
            let instanceID = String(decoding: buffer[cursor..<end], as: UTF16.self)
            cursor = end + 1

            guard let parsed = parseWindowsPCIVendorAndDevice(instanceID) else { continue }
            var service: String?
            var desc: String?
            var bus: UInt32?
            var address: UInt32?
            if let locate, let getStatus {
                var devInst: DWORD = 0
                let locRC = instanceID.withCString(encodedAs: UTF16.self) { idPtr in
                    locate(&devInst, idPtr, 0)
                }
                guard locRC == crSuccess else { continue }
                var status: ULONG = 0
                var problem: ULONG = 0
                guard getStatus(&status, &problem, devInst, 0) == crSuccess else { continue }
                guard (status & dnStarted) != 0 && (status & dnHasProblem) == 0 else { continue }
                service = readStringProperty(devInst, property: cmDrpService)
                desc = readStringProperty(devInst, property: cmDrpDeviceDesc).map(cleanWindowsDeviceDescription)
                bus = readDWORDProperty(devInst, property: cmDrpBusNumber)
                address = readDWORDProperty(devInst, property: cmDrpAddress)
            }
            devices.append(WindowsDisplayDevice(
                vendor: parsed.vendor,
                device: parsed.device,
                service: service,
                description: desc,
                bus: bus,
                address: address
            ))
        }
        return devices
    }

    static func windowsDisplayPCIVendorMap() -> [String: String] {
        guard let devices = enumerateWindowsDisplayDevices() else { return [:] }
        var entries: [(bus: UInt32, device: UInt32, function: UInt32, vendor: String)] = []
        for dev in devices {
            guard let bus = dev.bus, let addr = dev.address else { continue }
            let pciDev = (addr >> 16) & 0xFFFF
            let pciFn = addr & 0xFFFF
            entries.append((bus: bus, device: pciDev, function: pciFn, vendor: dev.vendor))
        }
        return buildWindowsPCIVendorLookup(entries: entries)
    }

    private static func detectGPUWindows() -> DetectedGPU? {
        if let displayDevices = enumerateWindowsDisplayDevices() {
            var integratedCandidate: DetectedGPU?
            for dev in displayDevices where dev.vendor == "8086" {
                if dev.service?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "basicdisplay" {
                    continue
                }
                let name = dev.description.flatMap { $0.isEmpty ? nil : $0 } ?? "Intel GPU (PCI 0x\(dev.device))"
                let discrete: Bool
                if let bus = dev.bus, let addr = dev.address {
                    let pciDev = (addr >> 16) & 0xFFFF
                    discrete = !(bus == 0 && pciDev == 2)
                } else {
                    discrete = isLikelyDiscreteIntelGPUDescription(name)
                }
                let detected = DetectedGPU(name: name, pciID: "0x\(dev.device)", isDiscrete: discrete)
                if discrete { return detected }
                if integratedCandidate == nil { integratedCandidate = detected }
            }
            return integratedCandidate
        }
        return detectGPUWindowsRegistryActiveControl()
    }

    private static func hasVulkanGPUHardwareWindows() -> Bool {
        if let displayDevices = enumerateWindowsDisplayDevices() {
            return displayDevices.contains { dev in
                (dev.vendor == "10de" || dev.vendor == "1002")
                    && dev.service?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "basicdisplay"
            }
        }
        return hasVulkanGPUWindowsRegistryActiveControl()
    }

    private static func readRegistryString(key: HKEY, valueName: String) -> String? {
        var dataType: DWORD = 0
        var byteCount: DWORD = 512
        var bytes = [UInt8](repeating: 0, count: Int(byteCount))
        var status = valueName.withCString(encodedAs: UTF16.self) { name in
            bytes.withUnsafeMutableBufferPointer { buf in
                RegQueryValueExW(key, name, nil, &dataType, buf.baseAddress, &byteCount)
            }
        }
        if status == LSTATUS(ERROR_MORE_DATA), byteCount > 0, byteCount <= 65_536 {
            bytes = [UInt8](repeating: 0, count: Int(byteCount))
            status = valueName.withCString(encodedAs: UTF16.self) { name in
                bytes.withUnsafeMutableBufferPointer { buf in
                    RegQueryValueExW(key, name, nil, &dataType, buf.baseAddress, &byteCount)
                }
            }
        }
        guard status == LSTATUS(ERROR_SUCCESS),
              dataType == DWORD(REG_SZ) || dataType == DWORD(REG_EXPAND_SZ) else {
            return nil
        }
        let unitCount = min(Int(byteCount), bytes.count) / MemoryLayout<UInt16>.size
        var units: [UInt16] = []
        units.reserveCapacity(unitCount)
        for i in 0..<unitCount {
            let lo = UInt16(bytes[i * 2])
            let hi = UInt16(bytes[i * 2 + 1])
            let codeUnit = lo | (hi << 8)
            if codeUnit == 0 { break }
            units.append(codeUnit)
        }
        return String(decoding: units, as: UTF16.self)
    }

    private static func activeDisplayInstanceFromRegistry(parentKey: HKEY, hardwareID: String) -> (desc: String?, found: Bool) {
        var hwKey: HKEY?
        let rc = hardwareID.withCString(encodedAs: UTF16.self) { name in
            RegOpenKeyExW(parentKey, name, 0, REGSAM(0x0002_0019), &hwKey)
        }
        guard rc == LSTATUS(ERROR_SUCCESS), let openedHwKey = hwKey else { return (nil, false) }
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

            var instKey: HKEY?
            let instRC = instanceName.withCString(encodedAs: UTF16.self) { path in
                RegOpenKeyExW(openedHwKey, path, 0, REGSAM(0x0002_0019), &instKey)
            }
            guard instRC == LSTATUS(ERROR_SUCCESS), let openedInstKey = instKey else { continue }
            defer { RegCloseKey(openedInstKey) }

            var controlKey: HKEY?
            let ctrlRC = "Control".withCString(encodedAs: UTF16.self) { path in
                RegOpenKeyExW(openedInstKey, path, 0, REGSAM(0x0002_0019), &controlKey)
            }
            guard ctrlRC == LSTATUS(ERROR_SUCCESS), let openedCtrl = controlKey else { continue }
            RegCloseKey(openedCtrl)

            let classGUID = readRegistryString(key: openedInstKey, valueName: "ClassGUID")?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard classGUID == displayClassGUID else { continue }
            let service = readRegistryString(key: openedInstKey, valueName: "Service")?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard service != "basicdisplay" else { continue }

            let desc = readRegistryString(key: openedInstKey, valueName: "DeviceDesc")
                .map(cleanWindowsDeviceDescription)
            return (desc, true)
        }
        return (nil, false)
    }

    private static func detectGPUWindowsRegistryActiveControl() -> DetectedGPU? {
        let subkey = "SYSTEM\\CurrentControlSet\\Enum\\PCI"
        var hKey: HKEY?
        let openStatus = subkey.withCString(encodedAs: UTF16.self) { path in
            RegOpenKeyExW(HKEY_LOCAL_MACHINE, path, 0, REGSAM(0x0002_0019), &hKey)
        }
        guard openStatus == LSTATUS(ERROR_SUCCESS), let key = hKey else { return nil }
        defer { RegCloseKey(key) }

        var integratedCandidate: DetectedGPU?
        var index: DWORD = 0
        var buffer = [WCHAR](repeating: 0, count: 256)
        while true {
            var length = DWORD(buffer.count)
            let status = RegEnumKeyExW(key, index, &buffer, &length, nil, nil, nil, nil)
            if status == LSTATUS(ERROR_NO_MORE_ITEMS) { break }
            index += 1
            guard status == LSTATUS(ERROR_SUCCESS) else { continue }
            let hwID = String(decoding: buffer[..<Int(length)], as: UTF16.self)
            guard let parsed = parseWindowsPCIVendorAndDevice(hwID), parsed.vendor == "8086" else { continue }
            let result = activeDisplayInstanceFromRegistry(parentKey: key, hardwareID: hwID)
            guard result.found else { continue }
            let name = result.desc.flatMap { $0.isEmpty ? nil : $0 } ?? "Intel GPU (PCI 0x\(parsed.device))"
            let discrete = isLikelyDiscreteIntelGPUDescription(name)
            let detected = DetectedGPU(name: name, pciID: "0x\(parsed.device)", isDiscrete: discrete)
            if discrete { return detected }
            if integratedCandidate == nil { integratedCandidate = detected }
        }
        return integratedCandidate
    }

    private static func hasVulkanGPUWindowsRegistryActiveControl() -> Bool {
        let subkey = "SYSTEM\\CurrentControlSet\\Enum\\PCI"
        var hKey: HKEY?
        let openStatus = subkey.withCString(encodedAs: UTF16.self) { path in
            RegOpenKeyExW(HKEY_LOCAL_MACHINE, path, 0, REGSAM(0x0002_0019), &hKey)
        }
        guard openStatus == LSTATUS(ERROR_SUCCESS), let key = hKey else { return false }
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
            guard let parsed = parseWindowsPCIVendorAndDevice(hwID),
                  parsed.vendor == "10de" || parsed.vendor == "1002" else { continue }
            if activeDisplayInstanceFromRegistry(parentKey: key, hardwareID: hwID).found {
                return true
            }
        }
        return false
    }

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

/// Metadata for an eligible NVIDIA or AMD Vulkan GPU exposed by `LlamaEmbedder` on Linux/Windows.
public struct VulkanGPUInfo: Sendable, Equatable {
    public let name: String
    public let vendor: String
    public let pciID: String?
    public let isDiscrete: Bool
    public let memoryBytes: UInt64

    public init(name: String, vendor: String, pciID: String? = nil, isDiscrete: Bool, memoryBytes: UInt64) {
        self.name = name
        self.vendor = vendor
        self.pciID = pciID
        self.isDiscrete = isDiscrete
        self.memoryBytes = memoryBytes
    }
}

/// Strict NVIDIA (`0x10de`) / AMD (`0x1002`) Vulkan GPU classifier and sorter used by `LlamaEmbedder` on Linux/Windows.
/// Intel GPUs (`0x8086`) are explicitly excluded from Vulkan so they route through OpenVINO instead, and software or
/// translation renderers (`llvmpipe`, `SwiftShader`, `Microsoft Basic`, `Dozen`) are always rejected.
public enum VulkanDeviceFilter {
    public enum Vendor: String, Sendable, Equatable {
        case nvidia
        case amd
        case intel
        case other
    }

    public struct DeviceDescriptor: Sendable, Equatable {
        public let backendName: String
        public let name: String
        public let description: String
        public let pciBusID: String?
        public let isGPU: Bool
        public let isDiscrete: Bool
        public let memoryBytes: UInt64

        public init(backendName: String, name: String, description: String, pciBusID: String? = nil,
                    isGPU: Bool, isDiscrete: Bool, memoryBytes: UInt64) {
            self.backendName = backendName
            self.name = name
            self.description = description
            self.pciBusID = pciBusID
            self.isGPU = isGPU
            self.isDiscrete = isDiscrete
            self.memoryBytes = memoryBytes
        }
    }

    public struct SelectionResult: Sendable, Equatable {
        public let eligible: [VulkanGPUInfo]
        public let eligibleIndices: [Int]
        public let skippedIntel: [String]

        public init(eligible: [VulkanGPUInfo], eligibleIndices: [Int], skippedIntel: [String]) {
            self.eligible = eligible
            self.eligibleIndices = eligibleIndices
            self.skippedIntel = skippedIntel
        }
    }

    /// Parses a PCI bus ID (`dddd:bb:dd.f`, e.g. `"0000:01:00.0"`) strictly rejecting malformed or path-traversal strings.
    public static func parsePCIBusAddress(_ raw: String) -> (domain: UInt32, bus: UInt32, device: UInt32, function: UInt32)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("\\") else { return nil }
        let colonParts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard colonParts.count == 3 else { return nil }
        let dotParts = colonParts[2].split(separator: ".", omittingEmptySubsequences: false)
        guard dotParts.count == 2 else { return nil }

        let domainStr = colonParts[0]
        let busStr = colonParts[1]
        let devStr = dotParts[0]
        let fnStr = dotParts[1]
        guard (1...4).contains(domainStr.count),
              (1...2).contains(busStr.count),
              (1...2).contains(devStr.count),
              fnStr.count == 1 else {
            return nil
        }
        guard domainStr.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              busStr.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              devStr.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              fnStr.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let domain = UInt32(domainStr, radix: 16),
              let bus = UInt32(busStr, radix: 16),
              let device = UInt32(devStr, radix: 16),
              let function = UInt32(fnStr, radix: 16) else {
            return nil
        }
        return (domain, bus, device, function)
    }

    /// Normalizes a valid PCI bus ID to lowercase `"dddd:bb:dd.f"`.
    public static func normalizePCIBusID(_ raw: String) -> String? {
        guard let parsed = parsePCIBusAddress(raw) else { return nil }
        return String(format: "%04x:%02x:%02x.%x", parsed.domain, parsed.bus, parsed.device, parsed.function)
    }

    private static func isValidHexVendorID(_ raw: String) -> Bool {
        let stripped = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "0x", with: "")
        return (1...4).contains(stripped.count) && stripped.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    /// Maps an exact PCI vendor ID (`0x10de`, `0x1002`, `0x8086`) to a `Vendor`.
    public static func classifyPCIVendorID(_ raw: String) -> Vendor {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "0x", with: "")
        switch normalized {
        case "10de": return .nvidia
        case "1002": return .amd
        case "8086": return .intel
        default: return .other
        }
    }

    /// True for software or translation Vulkan renderers that must never be selected as a GPU.
    public static func isSoftwareOrVirtualRenderer(_ description: String) -> Bool {
        let lower = description.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let blocked = ["llvmpipe", "swiftshader", "microsoft basic", "dozen", "lavapipe", "direct3d12"]
        return blocked.contains { lower.contains($0) }
    }

    /// Strict description fallback classifier used only when PCI bus lookup is unavailable or misses.
    public static func classifyDescription(_ description: String) -> Vendor {
        let lower = description.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return .other }
        if isSoftwareOrVirtualRenderer(lower) {
            return .other
        }
        let intelTokens = [
            "intel", "iris", "uhd graphics", "hd graphics", "arc(tm)", "arc graphics",
            "arc a3", "arc a5", "arc a7", "arc b5", "arc b7", "arc pro",
        ]
        if intelTokens.contains(where: { lower.contains($0) }) {
            return .intel
        }
        let nvidiaTokens = ["nvidia", "geforce", "rtx", "gtx", "quadro", "tesla"]
        if nvidiaTokens.contains(where: { lower.contains($0) }) {
            return .nvidia
        }
        let amdTokens = ["amd", "radeon", "radv", "firepro", "instinct"]
        if amdTokens.contains(where: { lower.contains($0) }) {
            return .amd
        }
        return .other
    }

    /// Classifies a Vulkan GPU device: rejects software renderers first, prefers exact PCI vendor lookup when
    /// available, and falls back to `classifyDescription` only when `pciBusID` is nil or PCI lookup misses.
    public static func classify(
        pciBusID: String?,
        description: String,
        lookupPCIVendor: (String) -> String?
    ) -> Vendor {
        if isSoftwareOrVirtualRenderer(description) {
            return .other
        }
        if let rawID = pciBusID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty,
           let vendorRaw = lookupPCIVendor(rawID)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !vendorRaw.isEmpty,
           isValidHexVendorID(vendorRaw) {
            return classifyPCIVendorID(vendorRaw)
        }
        return classifyDescription(description)
    }

    /// Filters a list of ggml backend device descriptors to eligible NVIDIA/AMD Vulkan GPUs,
    /// sorted discrete before integrated and then by descending VRAM (`memoryBytes`).
    public static func select(
        from devices: [DeviceDescriptor],
        lookupPCIVendor: (String) -> String?
    ) -> SelectionResult {
        var eligiblePairs: [(index: Int, info: VulkanGPUInfo)] = []
        var skippedIntel: [String] = []

        for (index, dev) in devices.enumerated() {
            guard dev.backendName == "Vulkan", dev.isGPU else { continue }
            let trimmedDesc = dev.description.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = !trimmedDesc.isEmpty ? trimmedDesc : dev.name
            let vendor = classify(pciBusID: dev.pciBusID, description: displayName, lookupPCIVendor: lookupPCIVendor)
            switch vendor {
            case .nvidia, .amd:
                eligiblePairs.append((
                    index: index,
                    info: VulkanGPUInfo(
                        name: displayName,
                        vendor: vendor.rawValue,
                        pciID: dev.pciBusID,
                        isDiscrete: dev.isDiscrete,
                        memoryBytes: dev.memoryBytes
                    )
                ))
            case .intel:
                skippedIntel.append(displayName)
            case .other:
                continue
            }
        }

        eligiblePairs.sort { lhs, rhs in
            if lhs.info.isDiscrete != rhs.info.isDiscrete {
                return lhs.info.isDiscrete && !rhs.info.isDiscrete
            }
            if lhs.info.memoryBytes != rhs.info.memoryBytes {
                return lhs.info.memoryBytes > rhs.info.memoryBytes
            }
            return lhs.index < rhs.index
        }

        return SelectionResult(
            eligible: eligiblePairs.map(\.info),
            eligibleIndices: eligiblePairs.map(\.index),
            skippedIntel: skippedIntel
        )
    }

    /// Looks up a PCI vendor ID (`0x10de`, `0x1002`, `0x8086`, …) from Linux sysfs `/sys/bus/pci/devices/<bdf>/vendor`.
    public static func lookupPCIVendorLinux(
        busID: String,
        sysPCIRoot: URL = URL(fileURLWithPath: "/sys/bus/pci/devices")
    ) -> String? {
        guard let normalized = normalizePCIBusID(busID) else { return nil }
        let vendorURL = sysPCIRoot.appendingPathComponent(normalized).appendingPathComponent("vendor")
        guard let raw = try? String(contentsOf: vendorURL, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Creates a platform-appropriate PCI bus-ID -> vendor-ID lookup closure for `select(from:lookupPCIVendor:)`.
    public static func makeSystemPCIVendorLookup() -> (String) -> String? {
        #if os(Linux)
        return { lookupPCIVendorLinux(busID: $0) }
        #elseif os(Windows)
        let vendorMap = IntelNPU.windowsDisplayPCIVendorMap()
        return { busID in
            guard let parsed = parsePCIBusAddress(busID) else { return nil }
            let key = String(format: "%02x:%02x.%x", parsed.bus & 0xFF, parsed.device & 0xFF, parsed.function & 0xF)
            return vendorMap[key]
        }
        #else
        return { _ in nil }
        #endif
    }
}
