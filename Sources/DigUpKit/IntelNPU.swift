import Foundation
#if os(Windows)
import WinSDK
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

    /// Detects an Intel NPU on this computer (Linux `/sys/class/accel`, Windows PCI registry).
    /// Respects `DIGUP_INTEL_NPU` (`0`/`false` disables, `ptl`/`lnl`/`arl`/`mtl`/`1` overrides for testing).
    public static func detect(environment: [String: String] = ProcessInfo.processInfo.environment) -> Device? {
        if let override = environment["DIGUP_INTEL_NPU"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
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

    /// Where auto-bootstrapped Intel NPU worker files live on this computer (`<appSupport>/npu-worker`).
    public static var installedWorkerDirectory: URL {
        AppPaths.applicationSupport.appendingPathComponent("npu-worker")
    }

    /// Candidate directories searched for the Intel NPU worker, in priority order.
    static func candidateWorkerDirectories(environment: [String: String] = ProcessInfo.processInfo.environment) -> [URL] {
        var candidates: [URL] = []
        if let chosen = environment["DIGUP_NPU_WORKER_DIR"], !chosen.isEmpty {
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
    public static func bundledWorkerScript(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        for folder in candidateWorkerDirectories(environment: environment) {
            let script = folder.appendingPathComponent("digup_npu_worker.py")
            if FileManager.default.fileExists(atPath: script.path) {
                return script
            }
        }
        return nil
    }

    /// Where the OpenVINO Intel NPU worker (`digup_npu_worker.py`) lives.
    /// Prefers a directory that already has BOTH `digup_npu_worker.py` and an executable Python runtime, so an
    /// auto-bootstrapped runtime in `<appSupport>/npu-worker` is chosen ahead of a script-only `<exe>/npu-worker`.
    public static func workerDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let candidates = candidateWorkerDirectories(environment: environment)
        for folder in candidates {
            let script = folder.appendingPathComponent("digup_npu_worker.py")
            if FileManager.default.fileExists(atPath: script.path),
               pythonExecutable(in: folder, environment: environment) != nil {
                return folder
            }
        }
        for folder in candidates {
            let script = folder.appendingPathComponent("digup_npu_worker.py")
            if FileManager.default.fileExists(atPath: script.path) {
                return folder
            }
        }
        return nil
    }

    /// The Python interpreter for an Intel NPU worker folder: `$DIGUP_NPU_PYTHON`, bundled `python/`, or `.venv/`.
    public static func pythonExecutable(in folder: URL,
                                        environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        if let chosen = environment["DIGUP_NPU_PYTHON"], !chosen.isEmpty {
            let url = URL(fileURLWithPath: chosen)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        #if os(Windows)
        let relative = ["python/python.exe", ".venv/Scripts/python.exe"]
        #else
        let relative = ["python/bin/python3", "python/bin/python", ".venv/bin/python", ".venv/bin/python3"]
        #endif
        for path in relative {
            let candidate = folder.appendingPathComponent(path)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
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

    /// Inspects `openvino-npu-cache` inside `indexFolder` and returns which stages have compiled `.blob` files plus total size.
    public static func cachedStages(in indexFolder: URL) -> (stages: [String], bytes: Int64) {
        let root = cacheDirectory(in: indexFolder)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: root.path) else {
            return ([], 0)
        }
        let prefix = "\(ModelFiles.IntelNPU.revision.prefix(12))-"
        var found = Set<String>()
        var totalBytes: Int64 = 0
        for entry in entries {
            let dir = root.appendingPathComponent(entry)
            guard let files = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            var hasBlob = false
            for file in files {
                let fileURL = dir.appendingPathComponent(file)
                if let size = (try? fm.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber {
                    totalBytes += size.int64Value
                    if size.int64Value > 0 && file.hasSuffix(".blob") { hasBlob = true }
                }
            }
            if hasBlob, entry.hasPrefix(prefix) {
                let tail = String(entry.dropFirst(prefix.count))
                for stage in expectedCacheStages where tail.hasSuffix("-\(stage)") {
                    found.insert(stage)
                }
            }
        }
        return (expectedCacheStages.filter { found.contains($0) }, totalBytes)
    }

    /// Probes the Intel NPU worker (`--probe`) to verify OpenVINO sees an Intel NPU.
    public static func probe(workerDir: URL? = nil,
                             environment: [String: String] = ProcessInfo.processInfo.environment) -> ProbeResult {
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
        process.arguments = ["-I", script.path, "--probe"]
        process.environment = environment
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return ProbeResult(available: false, error: "can't run Intel NPU probe: \(error)")
        }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let line = String(decoding: data, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? ""
        if let decoded = try? JSONDecoder().decode(ProbeResult.self, from: Data(line.utf8)) {
            return decoded
        }
        return ProbeResult(available: false, error: "Intel NPU probe returned unexpected output (exit \(process.terminationStatus))")
    }

    // MARK: Platform hardware detection

    #if os(Linux)
    private static func detectLinux() -> Device? {
        let accelRoot = URL(fileURLWithPath: "/sys/class/accel")
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: accelRoot.path) else {
            return nil
        }
        for entry in entries.sorted() {
            let deviceDir = accelRoot.appendingPathComponent(entry).appendingPathComponent("device")
            let vendor = (try? String(contentsOf: deviceDir.appendingPathComponent("vendor"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard vendor == "0x8086" else { continue }
            let deviceID = (try? String(contentsOf: deviceDir.appendingPathComponent("device"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let devNode = "/dev/accel/\(entry)"
            guard FileManager.default.fileExists(atPath: devNode) else { continue }
            let gen = deviceID.flatMap { generation(forPCIDeviceID: $0) } ?? .generic
            let name = "Intel NPU (\(entry)\(deviceID.map { ", \($0)" } ?? ""))"
            return Device(generation: gen, name: name, pciDeviceID: deviceID)
        }
        return nil
    }
    #endif

    #if os(Windows)
    private static func detectWindows() -> Device? {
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
            let name = String(decoding: buffer[..<Int(length)], as: UTF16.self).uppercased()
            guard name.hasPrefix("VEN_8086&DEV_") else { continue }
            let afterDev = name.dropFirst("VEN_8086&DEV_".count)
            let pciID = String(afterDev.prefix(4))
            if let gen = generation(forPCIDeviceID: pciID) {
                return Device(generation: gen, name: "Intel NPU (PCI 0x\(pciID.lowercased()))",
                              pciDeviceID: "0x\(pciID.lowercased())")
            }
        }
        return nil
    }
    #endif
}
