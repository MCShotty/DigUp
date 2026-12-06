import Foundation

/// Automatic, zero-prerequisite first-launch installer for DigUp's Intel NPU Python worker
/// (`LiteRT-LM` + `OpenVINO`). Runs only on Windows x64 and Linux x64 machines where `IntelNPU.detect()`
/// finds an Intel NPU and no worker Python runtime is installed yet.
///
/// Everything installs under `<appSupport>/npu-worker` (never touching system Python or global PATH):
///   1. Downloads Astral's standalone `uv` binary (pinned version + SHA-256 verified) if `uv` isn't already available.
///   2. Downloads standalone Python 3.12 via `uv` into `npu-worker/python` and creates `npu-worker/.venv`.
///   3. Installs `litert-lm-api`, `openvino`, `numpy`, `pillow`, `huggingface-hub` (plus `ai-edge-litert` on Linux
///      for `libLiteRtDispatch_IntelOpenvino.so`).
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

    /// Python packages installed into the isolated Intel NPU worker environment.
    public static var packages: [String] {
        [
            "openvino>=2026.4.0",
            "tokenizers>=0.20",
            "numpy>=2.0",
            "pillow>=10.0",
        ]
    }

    public struct BootstrapError: Error, CustomStringConvertible {
        public let description: String
        public init(_ description: String) { self.description = description }
    }

    /// Ensures the Intel NPU worker directory has both `digup_npu_worker.py` and an installed Python runtime.
    /// Returns the ready worker directory. Safe to call repeatedly: returns immediately once `.ready` matches.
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
        let stampFile = target.appendingPathComponent(".ready")
        if let existingStamp = try? String(contentsOf: stampFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           existingStamp == runtimeStamp,
           IntelNPU.pythonExecutable(in: target, environment: environment) != nil {
            try syncWorkerScript(into: target, environment: environment)
            return target
        }

        if environment["DIGUP_NPU_NO_BOOTSTRAP"] == "1" {
            throw BootstrapError("Intel NPU auto-setup disabled by DIGUP_NPU_NO_BOOTSTRAP=1")
        }

        guard let uvArchive = UV.currentHost else {
            throw BootstrapError("Intel NPU auto-setup is supported on Windows x64 and Linux x64 only")
        }

        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try syncWorkerScript(into: target, environment: environment)

        let uv = try ensureUV(in: target, archive: uvArchive, environment: environment, onStage: onStage)

        var uvEnv = environment
        let pythonDir = target.appendingPathComponent("python")
        let cacheDir = target.appendingPathComponent(".uv-cache")
        uvEnv["UV_PYTHON_INSTALL_DIR"] = pythonDir.path
        uvEnv["UV_PYTHON_DOWNLOADS"] = "automatic"
        uvEnv["UV_CACHE_DIR"] = cacheDir.path
        // Use the OS certificate store so uv works behind antivirus HTTPS inspection and corporate/school proxies.
        uvEnv["UV_SYSTEM_CERTS"] = "true"
        uvEnv["UV_NATIVE_TLS"] = "true"

        onStage("installing_python")
        let venvDir = target.appendingPathComponent(".venv")
        try runProcess(
            executable: uv,
            arguments: ["venv", "--python", "3.12", "--clear", venvDir.path],
            environment: uvEnv
        )

        guard let venvPython = IntelNPU.pythonExecutable(in: target, environment: environment) else {
            throw BootstrapError("uv created \(venvDir.path) without a Python executable")
        }

        onStage("installing_packages")
        try runProcess(
            executable: uv,
            arguments: ["pip", "install", "--python", venvPython.path] + packages,
            environment: uvEnv
        )

        // Remove temporary download cache to keep disk footprint tidy.
        try? fm.removeItem(at: cacheDir)
        try Data((runtimeStamp + "\n").utf8).writeReplacing(stampFile)
        return target
    }

    /// Copies the bundled or repository `digup_npu_worker.py` (and `pyproject.toml`) into `target` if newer or missing.
    static func syncWorkerScript(into target: URL, environment: [String: String]) throws {
        guard let sourceScript = IntelNPU.bundledWorkerScript(environment: environment) else {
            throw BootstrapError("bundled digup_npu_worker.py not found")
        }
        let fm = FileManager.default
        let destScript = target.appendingPathComponent("digup_npu_worker.py")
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
                try? tomlData.writeReplacing(destToml)
            }
        }
    }

    /// Locates `uv` (cached in `target/bin`, on `PATH`, or downloaded & SHA-256 verified from GitHub Releases).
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
        if fm.isExecutableFile(atPath: localUV.path) {
            return localUV
        }
        if let onPath = findOnPath(binaryName, environment: environment) {
            return onPath
        }

        onStage("downloading_uv")
        let downloadsDir = target.appendingPathComponent(".downloads")
        try fm.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: downloadsDir) }

        let downloaded = try downloadFile(archive, into: downloadsDir)
        let digest = try ModelFiles.sha256(of: downloaded)
        guard digest == archive.sha256 else {
            throw BootstrapError("\(archive.name) checksum mismatch (got \(digest), expected \(archive.sha256))")
        }

        let unpackDir = downloadsDir.appendingPathComponent("unpacked")
        try fm.createDirectory(at: unpackDir, withIntermediateDirectories: true)
        #if os(Windows)
        let tar = URL(fileURLWithPath: "C:\\Windows\\System32\\tar.exe")
        try runProcess(executable: tar, arguments: ["-xf", downloaded.path, "-C", unpackDir.path], environment: environment)
        #else
        let tar = findOnPath("tar", environment: environment) ?? URL(fileURLWithPath: "/usr/bin/tar")
        try runProcess(executable: tar, arguments: ["-xzf", downloaded.path, "-C", unpackDir.path], environment: environment)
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

    private static func downloadFile(_ file: ModelFiles.File, into folder: URL) throws -> URL {
        let finished = DispatchSemaphore(value: 0)
        let box = OutcomeBox()
        let fetcher = FileFetcher(
            file: file,
            folder: folder,
            progress: { _ in },
            waiting: {},
            done: { outcome in
                box.outcome = outcome
                finished.signal()
            }
        )
        fetcher.start()
        finished.wait()
        switch box.outcome {
        case .downloaded(let partial):
            return partial
        case .failed(let message, _):
            throw BootstrapError("failed to download \(file.name): \(message)")
        case nil:
            throw BootstrapError("download of \(file.name) stopped unexpectedly")
        }
    }

    private static func runProcess(executable: URL, arguments: [String], environment: [String: String]) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        let stderr = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderr
        try process.run()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let tail = String(decoding: errData, as: UTF8.self)
                .split(separator: "\n")
                .suffix(6)
                .joined(separator: " | ")
            throw BootstrapError("\(executable.lastPathComponent) exited \(process.terminationStatus): \(tail)")
        }
    }

    private static func findOnPath(_ name: String, environment: [String: String]) -> URL? {
        #if os(Windows)
        let sep: Character = ";"
        #else
        let sep: Character = ":"
        #endif
        let pathValue = environment["PATH"] ?? environment["Path"] ?? ""
        for entry in pathValue.split(separator: sep) where !entry.isEmpty {
            let candidate = URL(fileURLWithPath: String(entry)).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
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

    private static func samePath(_ a: URL, _ b: URL) -> Bool {
        func normalize(_ url: URL) -> String {
            var p = url.standardizedFileURL.path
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

    private final class OutcomeBox: @unchecked Sendable {
        var outcome: FileFetcher.Outcome?
    }
}
