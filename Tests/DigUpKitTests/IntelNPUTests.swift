import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import DigUpKit

/// Intel NPU detection, OpenVINO model selection, worker config, bootstrap helpers, and cost tracking.
@Suite final class IntelNPUTests {
    let folder: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = caches.appendingPathComponent("DigUpIntelNPUTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    private static func writeStubExecutable(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(Windows)
        let systemRoot = IntelNPUBootstrap.envValue("SystemRoot") ?? "C:\\Windows"
        let candidates = [
            URL(fileURLWithPath: systemRoot).appendingPathComponent("System32\\hostname.exe"),
            URL(fileURLWithPath: systemRoot).appendingPathComponent("System32\\where.exe"),
            URL(fileURLWithPath: "C:\\Windows\\System32\\hostname.exe"),
            URL(fileURLWithPath: "C:\\Windows\\System32\\where.exe"),
        ]
        guard let source = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw NSError(
                domain: "IntelNPUTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "no System32 stub PE binary found"]
            )
        }
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.copyItem(at: source, to: url)
        #else
        try Data("#!/bin/sh\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        #endif
    }

    @Test func mapsPCIDeviceIDsToGenerations() {
        #expect(IntelNPU.generation(forPCIDeviceID: "0x7d1d") == .meteorLake)
        #expect(IntelNPU.generation(forPCIDeviceID: "AD1D") == .arrowLake)
        #expect(IntelNPU.generation(forPCIDeviceID: "0x643e") == .lunarLake)
        #expect(IntelNPU.generation(forPCIDeviceID: "0xb03e") == .pantherLake)
        #expect(IntelNPU.generation(forPCIDeviceID: "0x1234") == nil)
        #expect(IntelNPU.Generation.pantherLake.usesPrecompiledPTL == true)
        #expect(IntelNPU.Generation.lunarLake.usesPrecompiledPTL == false)
    }

    @Test func environmentOverridesHardwareDetection() {
        #expect(IntelNPU.detect(environment: ["DIGUP_INTEL_NPU": "0"]) == nil)
        #expect(IntelNPU.detect(environment: ["DIGUP_INTEL_NPU": "ptl"])?.generation == .pantherLake)
        #expect(IntelNPU.detect(environment: ["DIGUP_INTEL_NPU": "lnl"])?.generation == .lunarLake)
        #expect(IntelNPU.detect(environment: ["DIGUP_INTEL_NPU": "arl"])?.generation == .arrowLake)
        #expect(IntelNPU.detect(environment: ["DIGUP_INTEL_NPU": "mtl"])?.generation == .meteorLake)
        #expect(IntelNPU.detect(environment: ["DIGUP_INTEL_NPU": "1"])?.generation == .generic)
    }

    @Test func selectsAndLocatesOpenVINOModelFiles() throws {
        #expect(ModelFiles.IntelNPU.all.count == 12)
        #expect(ModelFiles.IntelNPU.textFiles.count == 4)
        #expect(ModelFiles.IntelNPU.fusionFiles.count == 3)
        #expect(ModelFiles.IntelNPU.visionFiles.count == 3)
        #expect(ModelFiles.IntelNPU.audioFiles.count == 2)
        // Combined SHA-256 across text, vision, and audio revisions (matches digup_npu_worker.py MODEL_REVISION).
        #expect(ModelFiles.IntelNPU.revision == "346875cca1891b4e27514ffbbb6d987d3225c12c65ba8cde9544d95e045387a1")
        #expect(IntelNPU.modelInfo.revision == ModelFiles.IntelNPU.revision)
        for file in ModelFiles.IntelNPU.all {
            #expect(file.sha256.count == 64)
            #expect(file.name.hasPrefix("intel-npu/"))
            #expect(!file.remotePath.hasPrefix("intel-npu/"))
            #expect(file.url.absoluteString.hasPrefix("https://huggingface.co/arankays/embeddinggemma-2-"))
            #expect(file.url.absoluteString.hasSuffix("/\(file.remotePath)"))
        }

        // Exact-size checking in ModelFiles.missing rejects truncated files and directories.
        let modelsDir = folder.appendingPathComponent("models")
        let npuDir = modelsDir.appendingPathComponent(ModelFiles.IntelNPU.folderName)
        try FileManager.default.createDirectory(at: npuDir, withIntermediateDirectories: true)
        let smallText = ModelFiles.File(name: "intel-npu/text.onnx", bytes: 16, sha256: String(repeating: "a", count: 64))
        let smallFusion = ModelFiles.File(name: "intel-npu/fusion.onnx", bytes: 24, sha256: String(repeating: "b", count: 64))
        #expect(ModelFiles.IntelNPU.locate(in: [modelsDir], required: [smallText], environment: [:]) == nil)

        // Truncated file (4 bytes instead of 16) must still be considered missing.
        try Data("stub".utf8).write(to: modelsDir.appendingPathComponent(smallText.name))
        #expect(ModelFiles.missing(in: modelsDir, files: [smallText]).count == 1)
        #expect(ModelFiles.IntelNPU.locate(in: [modelsDir], required: [smallText], environment: [:]) == nil)

        // Exact expected size passes.
        try Data(repeating: 0x11, count: 16).write(to: modelsDir.appendingPathComponent(smallText.name))
        #expect(ModelFiles.missing(in: modelsDir, files: [smallText]).isEmpty)
        #expect(ModelFiles.IntelNPU.locate(in: [modelsDir], required: [smallText], environment: [:])?.path == npuDir.path)
        #expect(ModelFiles.IntelNPU.locate(in: [modelsDir], required: [smallText, smallFusion], environment: [:]) == nil)

        // A directory with the same name must never satisfy `missing`.
        try FileManager.default.createDirectory(at: modelsDir.appendingPathComponent(smallFusion.name), withIntermediateDirectories: true)
        #expect(ModelFiles.missing(in: modelsDir, files: [smallFusion]).count == 1)
        try FileManager.default.removeItem(at: modelsDir.appendingPathComponent(smallFusion.name))
        try Data(repeating: 0x22, count: 24).write(to: modelsDir.appendingPathComponent(smallFusion.name))
        #expect(ModelFiles.IntelNPU.locate(in: [modelsDir], required: [smallText, smallFusion], environment: [:])?.path == npuDir.path)

        #if !os(Windows)
        // Sparse files on POSIX verify full `ModelFiles.IntelNPU.locate` textOnly vs full (text + fusion + vision + audio).
        let fullModelsDir = folder.appendingPathComponent("models-full")
        let fullNPUDir = fullModelsDir.appendingPathComponent(ModelFiles.IntelNPU.folderName)
        try FileManager.default.createDirectory(at: fullNPUDir, withIntermediateDirectories: true)
        func writeSparse(_ file: ModelFiles.File) throws {
            let dest = fullModelsDir.appendingPathComponent(file.name)
            _ = FileManager.default.createFile(atPath: dest.path, contents: nil)
            let h = try FileHandle(forWritingTo: dest)
            defer { try? h.close() }
            try h.truncate(atOffset: UInt64(file.bytes))
        }
        for file in ModelFiles.IntelNPU.textFiles { try writeSparse(file) }
        #expect(ModelFiles.IntelNPU.locate(in: [fullModelsDir], textOnly: true, environment: [:])?.path == fullNPUDir.path)
        #expect(ModelFiles.IntelNPU.locate(in: [fullModelsDir], textOnly: false, environment: [:]) == nil)
        for file in ModelFiles.IntelNPU.fusionFiles + ModelFiles.IntelNPU.visionFiles + ModelFiles.IntelNPU.audioFiles {
            try writeSparse(file)
        }
        #expect(ModelFiles.IntelNPU.locate(in: [fullModelsDir], textOnly: false, environment: [:])?.path == fullNPUDir.path)
        #endif
    }

    @Test func cachedCopyResolvesRemotePathAndIgnoresEmptyHFEnv() throws {
        let hfHome = folder.appendingPathComponent("hf-home")
        let customFile = ModelFiles.File(
            name: "intel-npu/model_text_q32.onnx",
            bytes: 12,
            sha256: String(repeating: "0", count: 64),
            repository: "arankays/embeddinggemma-2-text-int8-cw-onnx",
            revision: "1e53edbfc9581825c13a0e057e098418dbab5196",
            remotePath: "onnx/model_text_q32.onnx"
        )
        // Empty HF_HUB_CACHE must fall through to HF_HOME/hub instead of resolving cwd.
        let env = ["HF_HUB_CACHE": "   ", "HF_HOME": hfHome.path]
        let snap = ModelFiles.huggingFaceSnapshot(
            repository: customFile.repository,
            revision: customFile.revision,
            environment: env
        )
        let cachedTarget = snap.appendingPathComponent(customFile.remotePath)
        try FileManager.default.createDirectory(at: cachedTarget.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x42, count: 12).write(to: cachedTarget)

        let found = ModelFiles.cachedCopy(of: customFile, environment: env)
        #expect(found != nil)
        #expect(found.map { IntelNPU.samePath($0, cachedTarget) } == true)

        // Default File.remotePath matches name for backwards-compatible init.
        let legacyFile = ModelFiles.File(name: "example.gguf", bytes: 4, sha256: String(repeating: "a", count: 64))
        #expect(legacyFile.remotePath == "example.gguf")
    }

    @Test func buildsIntelNPUWorkerConfig() throws {
        let workerDir = folder.appendingPathComponent("npu-worker")
        #if os(Windows)
        let binDir = workerDir.appendingPathComponent(".venv/Scripts")
        let pythonName = "python.exe"
        #else
        let binDir = workerDir.appendingPathComponent(".venv/bin")
        let pythonName = "python"
        #endif
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let python = binDir.appendingPathComponent(pythonName)
        try Self.writeStubExecutable(to: python)
        let script = workerDir.appendingPathComponent("digup_npu_worker.py")
        try Data("print('ok')\n".utf8).write(to: script)
        let model = folder.appendingPathComponent("intel-npu")
        let cache = folder.appendingPathComponent("cache")

        let config = try WorkerConfig.intelNPU(workerDir, model: model, cacheDir: cache)
        #expect(config.executable.path == python.path)
        #expect(config.arguments == ["-I", "-u", script.path, "--model", model.path, "--cache-dir", cache.path])
        #expect(IntelNPU.workerDirectory(environment: ["DIGUP_NPU_WORKER_DIR": workerDir.path])?.path == workerDir.path)
    }

    @Test func pythonExecutablePrefersVenvOverBundledPythonAndSkipsDirectories() throws {
        let workerDir = folder.appendingPathComponent("python-precedence")
        #if os(Windows)
        let venvPy = workerDir.appendingPathComponent(".venv/Scripts/python.exe")
        let basePy = workerDir.appendingPathComponent("python/python.exe")
        #else
        let venvPy = workerDir.appendingPathComponent(".venv/bin/python")
        let basePy = workerDir.appendingPathComponent("python/bin/python3")
        #endif
        try Self.writeStubExecutable(to: venvPy)
        try Self.writeStubExecutable(to: basePy)

        // `.venv` must win over `python/`.
        #expect(IntelNPU.pythonExecutable(in: workerDir, environment: [:])?.path == venvPy.path)

        // A directory at DIGUP_NPU_PYTHON must not be accepted as an executable.
        let dirAsPython = folder.appendingPathComponent("not-a-file")
        try FileManager.default.createDirectory(at: dirAsPython, withIntermediateDirectories: true)
        #expect(IntelNPU.pythonExecutable(in: workerDir, environment: ["DIGUP_NPU_PYTHON": dirAsPython.path])?.path == venvPy.path)
    }

    @Test func bundledWorkerScriptExcludesTarget() throws {
        let targetDir = folder.appendingPathComponent("stale-target")
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try Data("# stale\n".utf8).write(to: targetDir.appendingPathComponent("digup_npu_worker.py"))

        let found = IntelNPU.bundledWorkerScript(
            environment: ["DIGUP_NPU_WORKER_DIR": targetDir.path],
            excluding: targetDir
        )
        if let found {
            #expect(!IntelNPU.samePath(found.deletingLastPathComponent(), targetDir))
        }
    }

    @Test func measuredCostsPersistsNPUDeviceAndRuntime() {
        var speed = MeasuredCosts.Speed(embedding: 1, ocr: 1, kinds: ["image": 0.4], device: "npu")
        speed.checks = 1
        speed.npuChecked = true
        speed.npuRuntime = IntelNPU.modelInfo.runtime
        MeasuredCosts.setSpeed(speed, in: folder, forgetTallies: true)
        let loaded = MeasuredCosts.load(from: folder)
        #expect(loaded.speed?.device == "npu")
        #expect(loaded.speed?.npuRuntime == IntelNPU.modelInfo.runtime)
        #expect(loaded.speed?.kinds?["image"] == 0.4)
    }

    @Test func bootstrapMetadataAndStampUpgradeCheck() throws {
        #expect(IntelNPUBootstrap.UV.windowsX64.sha256.count == 64)
        #expect(IntelNPUBootstrap.UV.linuxX64.sha256.count == 64)
        #expect(IntelNPUBootstrap.UV.windowsX64.url.absoluteString.contains("astral-sh/uv"))
        #expect(IntelNPUBootstrap.UV.linuxX64.url.absoluteString.contains("astral-sh/uv"))

        // An already-bootstrapped worker directory with matching runtimeStamp returns immediately.
        let target = folder.appendingPathComponent("bootstrapped-worker")
        #if os(Windows)
        let binDir = target.appendingPathComponent(".venv/Scripts")
        let pythonName = "python.exe"
        #else
        let binDir = target.appendingPathComponent(".venv/bin")
        let pythonName = "python"
        #endif
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let python = binDir.appendingPathComponent(pythonName)
        try Self.writeStubExecutable(to: python)
        try Data("print('worker')\n".utf8).write(to: target.appendingPathComponent("digup_npu_worker.py"))
        try Data((IntelNPUBootstrap.runtimeStamp + "\n").utf8).write(to: target.appendingPathComponent(".ready"))

        var stages: [String] = []
        let resolved = try IntelNPUBootstrap.ensureReady(
            target: target,
            environment: ["DIGUP_NPU_WORKER_DIR": target.path, "DIGUP_NPU_NO_BOOTSTRAP": "1"],
            onStage: { stages.append($0) }
        )
        #expect(resolved.path == target.path)
        #expect(stages.isEmpty)

        // An outdated v1 stamp in `target` must NOT short-circuit; with auto-bootstrap disabled it throws.
        try Data("litert-npu-runtime-v1\n".utf8).write(to: target.appendingPathComponent(".ready"))
        #expect(throws: IntelNPUBootstrap.BootstrapError.self) {
            _ = try IntelNPUBootstrap.ensureReady(
                target: target,
                environment: ["DIGUP_NPU_WORKER_DIR": target.path, "DIGUP_NPU_NO_BOOTSTRAP": "1"]
            )
        }
    }

    @Test func benchmarkRoundTripsAndCacheInspectionCountsExactDeviceBlobsOnly() throws {
        var speed = MeasuredCosts.Speed(embedding: 1, ocr: 1, kinds: ["docChunk": 1.1], device: "npu")
        speed.benchmark = MeasuredCosts.Benchmark(
            measuredAt: 1_750_000_000,
            npu: .init(text: 0.031, picture: 0.732, frame: 0.399, screen: 1.577, sound: 0.267, load: 2.1),
            gpu: .init(text: 0.080, picture: 0.285, frame: 0.155, screen: 0.613, sound: 0.475, load: 4.1),
            cpu: .init(text: 0.560, picture: 2.450, frame: 1.334, screen: 5.278, sound: 4.024, load: 4.5),
            npuAgreement: 0.992,
            gpuAgreement: 0.9997
        )
        MeasuredCosts.setSpeed(speed, in: folder, forgetTallies: true)
        let loaded = MeasuredCosts.load(from: folder)
        #expect(loaded.speed?.benchmark?.npu?.text == 0.031)
        #expect(loaded.speed?.benchmark?.cpu?.sound == 4.024)
        #expect(loaded.speed?.benchmark?.npuAgreement == 0.992)

        let cacheDir = IntelNPU.cacheDirectory(in: folder)
        let rev = String(ModelFiles.IntelNPU.revision.prefix(12))
        let q32Dir = cacheDir.appendingPathComponent("\(rev)-NPU-text_q32")
        let visDir = cacheDir.appendingPathComponent("\(rev)-NPU-vision_140")
        let cpuFallbackDir = cacheDir.appendingPathComponent("\(rev)-CPU-audio_10s")
        let staleRevDir = cacheDir.appendingPathComponent("000000000000-NPU-text_d256")
        let subDirInsideStage = q32Dir.appendingPathComponent("nested-dir")
        try FileManager.default.createDirectory(at: q32Dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: visDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cpuFallbackDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staleRevDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subDirInsideStage, withIntermediateDirectories: true)
        try Data(repeating: 0xAA, count: 1024).write(to: q32Dir.appendingPathComponent("graph.blob"))
        try Data(repeating: 0xBB, count: 2048).write(to: visDir.appendingPathComponent("graph.blob"))
        try Data(repeating: 0xCC, count: 4096).write(to: cpuFallbackDir.appendingPathComponent("graph.blob"))
        try Data(repeating: 0xDD, count: 8192).write(to: staleRevDir.appendingPathComponent("graph.blob"))

        // Default device ("NPU") excludes CPU fallback blobs, stale revisions, and subdirectory metadata.
        let cachedNPU = IntelNPU.cachedStages(in: folder)
        #expect(cachedNPU.stages == ["text_q32", "vision_140"])
        #expect(cachedNPU.bytes == 3072)

        // Querying device: "CPU" explicitly sees only CPU-cached stages.
        let cachedCPU = IntelNPU.cachedStages(in: folder, device: "CPU")
        #expect(cachedCPU.stages == ["audio_10s"])
        #expect(cachedCPU.bytes == 4096)
    }

    @Test func stripsAppImageLibraryAndPythonPaths() {
        let env = [
            "APPDIR": "/tmp/.mount_DigUp123/",
            "LD_LIBRARY_PATH": "/tmp/.mount_DigUp123/usr/lib:/usr/local/lib:/tmp/.mount_DigUp123x/lib",
            "PYTHONPATH": "/tmp/.mount_DigUp123/usr/lib/python3",
            "PATH": "/tmp/.mount_DigUp123/usr/bin:/usr/bin",
        ]
        let cleaned = IntelNPU.stripAppImageEntries(from: env)
        #expect(cleaned["LD_LIBRARY_PATH"] == "/usr/local/lib:/tmp/.mount_DigUp123x/lib")
        #expect(cleaned["PYTHONPATH"] == nil)
        #expect(cleaned["PATH"] == env["PATH"])

        // Root or empty APPDIR must never strip entries.
        let rootEnv = ["APPDIR": "/", "LD_LIBRARY_PATH": "/usr/lib:/opt/lib"]
        #expect(IntelNPU.stripAppImageEntries(from: rootEnv)["LD_LIBRARY_PATH"] == "/usr/lib:/opt/lib")
    }

    @Test func linuxDetectionRequiresIntelVPUDriverAndRWDeviceAccess() throws {
        let sysRoot = folder.appendingPathComponent("sys-accel")
        let devRoot = folder.appendingPathComponent("dev-accel")
        try FileManager.default.createDirectory(at: devRoot, withIntermediateDirectories: true)

        // Non-intel_vpu Intel accel device must be ignored.
        let accel0Dev = sysRoot.appendingPathComponent("accel0/device")
        try FileManager.default.createDirectory(at: accel0Dev, withIntermediateDirectories: true)
        try Data("0x8086\n".utf8).write(to: accel0Dev.appendingPathComponent("vendor"))
        try Data("0x643e\n".utf8).write(to: accel0Dev.appendingPathComponent("device"))
        try Data("DRIVER=habanalabs\n".utf8).write(to: accel0Dev.appendingPathComponent("uevent"))
        try Data().write(to: devRoot.appendingPathComponent("accel0"))

        #expect(IntelNPU.detectLinux(sysAccelRoot: sysRoot, devAccelRoot: devRoot, hasReadWriteAccess: { _ in true }) == nil)

        // Valid intel_vpu device without R/W permissions is rejected by detectLinux and surfaced by linuxAccessError.
        let accel1Dev = sysRoot.appendingPathComponent("accel1/device")
        try FileManager.default.createDirectory(at: accel1Dev, withIntermediateDirectories: true)
        try Data("0x8086\n".utf8).write(to: accel1Dev.appendingPathComponent("vendor"))
        try Data("0x643e\n".utf8).write(to: accel1Dev.appendingPathComponent("device"))
        try Data("PCI_ID=8086:643E\nDRIVER=intel_vpu\n".utf8).write(to: accel1Dev.appendingPathComponent("uevent"))
        try Data().write(to: devRoot.appendingPathComponent("accel1"))

        #expect(IntelNPU.detectLinux(sysAccelRoot: sysRoot, devAccelRoot: devRoot, hasReadWriteAccess: { _ in false }) == nil)
        let hint = IntelNPU.linuxAccessError(sysAccelRoot: sysRoot, devAccelRoot: devRoot, hasReadWriteAccess: { _ in false })
        #expect(hint?.contains("accel1") == true)
        #expect(hint?.contains("render") == true)

        // With R/W access, detectLinux returns the Lunar Lake device.
        let detected = IntelNPU.detectLinux(sysAccelRoot: sysRoot, devAccelRoot: devRoot, hasReadWriteAccess: { _ in true })
        #expect(detected?.generation == .lunarLake)
        #expect(detected?.pciDeviceID == "0x643e")
    }

    @Test func parsesWindowsPnPPCIInstanceIDs() {
        let lnl = IntelNPU.parseWindowsPCIInstanceID("PCI\\VEN_8086&DEV_643E&SUBSYS_00008086&REV_04\\3&11583659&0&58")
        #expect(lnl?.generation == .lunarLake)
        #expect(lnl?.pciDeviceID == "0x643e")

        let mtl = IntelNPU.parseWindowsPCIInstanceID("VEN_8086&DEV_7D1D&SUBSYS_1234")
        #expect(mtl?.generation == .meteorLake)

        #expect(IntelNPU.parseWindowsPCIInstanceID("PCI\\VEN_8086&DEV_1234\\1") == nil)
        #expect(IntelNPU.parseWindowsPCIInstanceID("PCI\\VEN_10DE&DEV_643E\\1") == nil)
    }

    @Test func findOnPathHandlesCaseInsensitiveQuotedWindowsPathAndSkipsDirectories() throws {
        #if os(Windows)
        let toolName = "mytool.exe"
        #else
        let toolName = "mytool"
        #endif
        let binDir = folder.appendingPathComponent("quoted bin")
        let fakeDirTool = folder.appendingPathComponent("dir-collision/\(toolName)")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeDirTool, withIntermediateDirectories: true)
        let realTool = binDir.appendingPathComponent(toolName)
        try Self.writeStubExecutable(to: realTool)

        // Case-insensitive Path lookup with empty PATH, quoted folder, and colliding directory earlier on Path.
        let winEnv = [
            "PATH": "",
            "Path": "\"\(folder.appendingPathComponent("dir-collision").path)\";\"\(binDir.path)\"",
        ]
        let found = IntelNPUBootstrap.findOnPath(toolName, environment: winEnv, isWindows: true)
        #expect(found?.path == realTool.path)
    }

    #if !os(Windows)
    @Test func samePathResolvesSymlinks() throws {
        let realDir = folder.appendingPathComponent("real-npu")
        let linkDir = folder.appendingPathComponent("link-npu")
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)
        #expect(IntelNPU.samePath(realDir, linkDir))
    }

    @Test func probeEnforcesTimeoutAndCapturesStderrTail() throws {
        let probeDir = folder.appendingPathComponent("probe-timeout")
        let binDir = probeDir.appendingPathComponent(".venv/bin")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let script = probeDir.appendingPathComponent("digup_npu_worker.py")
        try Data("# stub\n".utf8).write(to: script)

        // Stub executable that writes stderr and hangs past timeout.
        let hangPython = binDir.appendingPathComponent("python")
        try Data("#!/bin/sh\necho 'driver initializing' >&2\nexec sleep 10\n".utf8).write(to: hangPython)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hangPython.path)

        let started = Date()
        let timedOut = IntelNPU.probe(workerDir: probeDir, environment: [:], timeout: 0.4)
        let elapsed = Date().timeIntervalSince(started)
        #expect(timedOut.available == false)
        #expect(timedOut.error?.contains("timed out") == true)
        #expect(timedOut.error?.contains("driver initializing") == true)
        #expect(elapsed < 5.0)

        // Stub executable that fails with stderr diagnostic and non-JSON stdout.
        try Data("#!/bin/sh\necho 'missing libze_loader.so' >&2\nexit 2\n".utf8).write(to: hangPython)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hangPython.path)
        let failed = IntelNPU.probe(workerDir: probeDir, environment: [:], timeout: 5.0)
        #expect(failed.available == false)
        #expect(failed.error?.contains("exit 2") == true)
        #expect(failed.error?.contains("missing libze_loader.so") == true)

        // Stub executable that flushes valid JSON then hangs in driver/OpenCL teardown: probe must still succeed.
        try Data(
            "#!/bin/sh\nprintf '{\"available\":true,\"devices\":[\"CPU\",\"NPU\"],\"npu_available\":true,\"npu_name\":\"Intel(R) AI Boost\"}\\n'\nexec sleep 10\n".utf8
        ).write(to: hangPython)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hangPython.path)
        let hangStart = Date()
        let recovered = IntelNPU.probe(workerDir: probeDir, environment: [:], timeout: 8.0)
        let hangElapsed = Date().timeIntervalSince(hangStart)
        #expect(recovered.available == true)
        #expect(recovered.npuAvailable == true)
        #expect(recovered.npuName == "Intel(R) AI Boost")
        #expect(hangElapsed < 5.0)
    }
    #endif

    @Test func indexStoreReportsFailedFilesWithDetails() throws {
        let store = try IndexStore(directory: folder)
        let id = try store.insert(Candidate(
            path: "/tmp/broken.jpg", kind: .image, size: 123, mtime: 1000, inode: 1, device: 1
        ))
        try store.finish(id, state: "failed", detail: "corrupt jpeg header")
        let failed = try store.failedFiles(limit: 5)
        #expect(failed.count == 1)
        #expect(failed[0].path == "/tmp/broken.jpg")
        #expect(failed[0].kind == .image)
        #expect(failed[0].detail == "corrupt jpeg header")
    }

    @Test func parsesUVVersionsAndSplitsSemicolonExtensions() throws {
        #expect(IntelNPUBootstrap.parseUVVersion("uv 0.13.13 (abc 2026-01-01)")! == (0, 13, 13))
        #expect(IntelNPUBootstrap.parseUVVersion("uv 0.4.30")! == (0, 4, 30))
        #expect(IntelNPUBootstrap.isSupportedUVVersion((0, 13, 13)) == true)
        #expect(IntelNPUBootstrap.isSupportedUVVersion((0, 5, 0)) == true)
        #expect(IntelNPUBootstrap.isSupportedUVVersion((0, 4, 30)) == false)
        #expect(IntelNPUBootstrap.isSupportedUVVersion((1, 0, 0)) == true)

        let exts = IndexOptions.extensions("HEIC, .txt; *.PNG;*.raw *.md")
        #expect(exts == ["heic", "txt", "png", "raw", "md"])

        let srcDir = folder.appendingPathComponent("worker-src")
        let dstDir = folder.appendingPathComponent("worker-dst")
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
        try Data("# v2\n".utf8).write(to: srcDir.appendingPathComponent("digup_npu_worker.py"))
        try Data("# v1\n".utf8).write(to: dstDir.appendingPathComponent("digup_npu_worker.py"))
        let env = ["DIGUP_NPU_WORKER_DIR": srcDir.path]
        #expect(IntelNPU.scriptSyncNeeded(in: dstDir, environment: env) == true)
        try IntelNPUBootstrap.syncWorkerScriptLocked(into: dstDir, environment: env)
        #expect(IntelNPU.scriptSyncNeeded(in: dstDir, environment: env) == false)
    }

    #if !os(Windows)
    @Test func bootstrapLockEmitsWaitingAndTimesOutWhenContended() throws {
        let lockDir = folder.appendingPathComponent("lock-test")
        try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
        let lockFile = lockDir.appendingPathComponent(".bootstrap.lock")
        let fd = open(lockFile.path, O_CREAT | O_RDWR, mode_t(0o644))
        #expect(fd >= 0)
        defer {
            _ = flock(fd, LOCK_UN)
            _ = close(fd)
        }
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)

        var waited = false
        #expect(throws: IntelNPUBootstrap.BootstrapError.self) {
            try IntelNPUBootstrap.withBootstrapLock(in: lockDir, timeout: 0.25, onWaiting: { waited = true }) {}
        }
        #expect(waited == true)
    }

    @Test func fileLockSetsCloseOnExecSoChildrenDoNotHoldLock() throws {
        let lockFile = folder.appendingPathComponent("cloexec.lock")
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sh")
        sleeper.arguments = ["-c", "exec sleep 5"]
        sleeper.standardInput = FileHandle.nullDevice
        sleeper.standardOutput = FileHandle.nullDevice
        sleeper.standardError = FileHandle.nullDevice

        try FileLock.withLock(at: lockFile) {
            try sleeper.run()
        }
        defer {
            if sleeper.isRunning {
                sleeper.terminate()
                sleeper.waitUntilExit()
            }
        }

        // If O_CLOEXEC is set, the running child process did NOT inherit the lock fd,
        // so a non-blocking exclusive flock must succeed immediately.
        let fd = open(lockFile.path, O_RDWR | O_CLOEXEC)
        #expect(fd >= 0)
        defer {
            _ = flock(fd, LOCK_UN)
            _ = close(fd)
        }
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
    }
    #endif

    @Test func environmentOverridesIntelGPUDetection() {
        #expect(IntelNPU.detectGPU(environment: ["DIGUP_INTEL_GPU": "0"]) == nil)
        #expect(IntelNPU.detectGPU(environment: ["DIGUP_INTEL_GPU": "false"]) == nil)
        #expect(IntelNPU.detectGPU(environment: ["DIGUP_INTEL_GPU": "off"]) == nil)
        #expect(IntelNPU.detectGPU(environment: ["DIGUP_INTEL_GPU": "no"]) == nil)
        #expect(IntelNPU.gpuAccessError(environment: ["DIGUP_INTEL_GPU": "0"]) == nil)

        let generic = IntelNPU.detectGPU(environment: ["DIGUP_INTEL_GPU": "1"])
        #expect(generic == IntelNPU.DetectedGPU(name: "Intel GPU", pciID: nil, isDiscrete: false))

        let discrete = IntelNPU.detectGPU(environment: ["DIGUP_INTEL_GPU": "arc"])
        #expect(discrete?.isDiscrete == true)

        let namedArc = IntelNPU.detectGPU(environment: ["DIGUP_INTEL_GPU": "Intel(R) Arc(TM) A770 Graphics"])
        #expect(namedArc?.name == "Intel(R) Arc(TM) A770 Graphics")
        #expect(namedArc?.isDiscrete == true)

        let namedIGPU = IntelNPU.detectGPU(environment: ["DIGUP_INTEL_GPU": "Intel(R) Iris(R) Xe Graphics"])
        #expect(namedIGPU?.name == "Intel(R) Iris(R) Xe Graphics")
        #expect(namedIGPU?.isDiscrete == false)
    }

    #if !os(Windows)
    @Test func linuxGPUDetectionAccessErrorAndVulkanHardwareCheck() throws {
        let sysPCI = folder.appendingPathComponent("sys-pci-gpu")
        let devDRI = folder.appendingPathComponent("dev-dri")
        try FileManager.default.createDirectory(at: devDRI, withIntermediateDirectories: true)

        // Intel non-display PCI devices (network, NPU) must be ignored.
        let intelNet = sysPCI.appendingPathComponent("0000:00:14.3")
        try FileManager.default.createDirectory(at: intelNet, withIntermediateDirectories: true)
        try Data("0x8086\n".utf8).write(to: intelNet.appendingPathComponent("vendor"))
        try Data("0x028000\n".utf8).write(to: intelNet.appendingPathComponent("class"))
        try Data("0x7e40\n".utf8).write(to: intelNet.appendingPathComponent("device"))
        #expect(IntelNPU.detectGPULinux(sysPCIRoot: sysPCI, devDRIRoot: devDRI, hasReadWriteAccess: { _ in true }) == nil)
        #expect(IntelNPU.detectVulkanGPUHardwareLinux(sysPCIRoot: sysPCI) == false)

        // Integrated Intel GPU at 0000:00:02.0 with renderD128.
        let intelIGPU = sysPCI.appendingPathComponent("0000:00:02.0")
        try FileManager.default.createDirectory(at: intelIGPU.appendingPathComponent("drm/renderD128"), withIntermediateDirectories: true)
        try Data("0x8086\n".utf8).write(to: intelIGPU.appendingPathComponent("vendor"))
        try Data("0x030000\n".utf8).write(to: intelIGPU.appendingPathComponent("class"))
        try Data("0x7d55\n".utf8).write(to: intelIGPU.appendingPathComponent("device"))
        try Data().write(to: devDRI.appendingPathComponent("renderD128"))

        // Without R/W access: detectGPULinux returns nil, linuxGPUAccessError explains render group.
        #expect(IntelNPU.detectGPULinux(sysPCIRoot: sysPCI, devDRIRoot: devDRI, hasReadWriteAccess: { _ in false }) == nil)
        let err = IntelNPU.linuxGPUAccessError(sysPCIRoot: sysPCI, devDRIRoot: devDRI, hasReadWriteAccess: { _ in false })
        #expect(err?.contains("renderD128") == true)
        #expect(err?.contains("render") == true)

        // With R/W access: detects iGPU and has no access error.
        let igpu = IntelNPU.detectGPULinux(sysPCIRoot: sysPCI, devDRIRoot: devDRI, hasReadWriteAccess: { _ in true })
        #expect(igpu?.pciID == "0x7d55")
        #expect(igpu?.isDiscrete == false)
        #expect(IntelNPU.linuxGPUAccessError(sysPCIRoot: sysPCI, devDRIRoot: devDRI, hasReadWriteAccess: { _ in true }) == nil)
        // Intel GPU alone is NOT a Vulkan (NVIDIA/AMD) GPU.
        #expect(IntelNPU.detectVulkanGPUHardwareLinux(sysPCIRoot: sysPCI) == false)

        // Adding a discrete Intel Arc GPU at 0000:03:00.0 prefers discrete over iGPU.
        let intelDGPU = sysPCI.appendingPathComponent("0000:03:00.0")
        try FileManager.default.createDirectory(at: intelDGPU.appendingPathComponent("drm/renderD129"), withIntermediateDirectories: true)
        try Data("0x8086\n".utf8).write(to: intelDGPU.appendingPathComponent("vendor"))
        try Data("0x030000\n".utf8).write(to: intelDGPU.appendingPathComponent("class"))
        try Data("0x56a0\n".utf8).write(to: intelDGPU.appendingPathComponent("device"))
        try Data().write(to: devDRI.appendingPathComponent("renderD129"))

        let dgpu = IntelNPU.detectGPULinux(sysPCIRoot: sysPCI, devDRIRoot: devDRI, hasReadWriteAccess: { _ in true })
        #expect(dgpu?.pciID == "0x56a0")
        #expect(dgpu?.isDiscrete == true)

        // Adding an AMD audio function (class 0x040300) must NOT count as Vulkan GPU hardware.
        let amdAudio = sysPCI.appendingPathComponent("0000:06:00.1")
        try FileManager.default.createDirectory(at: amdAudio, withIntermediateDirectories: true)
        try Data("0x1002\n".utf8).write(to: amdAudio.appendingPathComponent("vendor"))
        try Data("0x040300\n".utf8).write(to: amdAudio.appendingPathComponent("class"))
        #expect(IntelNPU.detectVulkanGPUHardwareLinux(sysPCIRoot: sysPCI) == false)

        // Adding an NVIDIA Display-class device (class 0x030000) sets hasVulkanGPUHardware to true.
        let nvGPU = sysPCI.appendingPathComponent("0000:01:00.0")
        try FileManager.default.createDirectory(at: nvGPU, withIntermediateDirectories: true)
        try Data("0x10de\n".utf8).write(to: nvGPU.appendingPathComponent("vendor"))
        try Data("0x030000\n".utf8).write(to: nvGPU.appendingPathComponent("class"))
        #expect(IntelNPU.detectVulkanGPUHardwareLinux(sysPCIRoot: sysPCI) == true)

        // Swapping NVIDIA for AMD 3D controller (class 0x030200) also sets hasVulkanGPUHardware to true.
        try FileManager.default.removeItem(at: nvGPU)
        let amdGPU = sysPCI.appendingPathComponent("0000:06:00.0")
        try FileManager.default.createDirectory(at: amdGPU, withIntermediateDirectories: true)
        try Data("0x1002\n".utf8).write(to: amdGPU.appendingPathComponent("vendor"))
        try Data("0x030200\n".utf8).write(to: amdGPU.appendingPathComponent("class"))
        #expect(IntelNPU.detectVulkanGPUHardwareLinux(sysPCIRoot: sysPCI) == true)
    }
    #endif

    @Test func parsesWindowsPCIVendorDeviceDescriptionsAndBusLookup() {
        let intel = IntelNPU.parseWindowsPCIVendorAndDevice("PCI\\VEN_8086&DEV_7D55&SUBSYS_00008086&REV_08\\3&11583659&0&10")
        #expect(intel?.vendor == "8086")
        #expect(intel?.device == "7d55")
        let nv = IntelNPU.parseWindowsPCIVendorAndDevice("PCI\\VEN_10DE&DEV_2684&SUBSYS_12345678\\4&1")
        #expect(nv?.vendor == "10de")
        #expect(nv?.device == "2684")
        let amd = IntelNPU.parseWindowsPCIVendorAndDevice("VEN_1002&DEV_744C")
        #expect(amd?.vendor == "1002")
        #expect(amd?.device == "744c")
        #expect(IntelNPU.parseWindowsPCIVendorAndDevice("PCI\\VEN_ZZZZ&DEV_1234") == nil)

        #expect(IntelNPU.cleanWindowsDeviceDescription("@oem12.inf,%desc%;Intel(R) Arc(TM) Graphics") == "Intel(R) Arc(TM) Graphics")
        #expect(IntelNPU.cleanWindowsDeviceDescription("Intel(R) UHD Graphics 770") == "Intel(R) UHD Graphics 770")

        #expect(IntelNPU.isLikelyDiscreteIntelGPUDescription("Intel(R) Arc(TM) A770 Graphics") == true)
        #expect(IntelNPU.isLikelyDiscreteIntelGPUDescription("Intel(R) Arc(TM) B580 Graphics") == true)
        #expect(IntelNPU.isLikelyDiscreteIntelGPUDescription("Intel(R) Arc(TM) Graphics") == false)
        #expect(IntelNPU.isLikelyDiscreteIntelGPUDescription("Intel(R) UHD Graphics 770") == false)

        // Windows bus lookup drops colliding multi-domain keys with different vendors.
        let lookup = IntelNPU.buildWindowsPCIVendorLookup(entries: [
            (bus: 0, device: 2, function: 0, vendor: "8086"),
            (bus: 1, device: 0, function: 0, vendor: "10de"),
            (bus: 5, device: 0, function: 0, vendor: "1002"),
            (bus: 5, device: 0, function: 0, vendor: "8086"), // conflict -> removed
        ])
        #expect(lookup["00:02.0"] == "0x8086")
        #expect(lookup["01:00.0"] == "0x10de")
        #expect(lookup["05:00.0"] == nil)
    }

    @Test func workerConfigIntelNPUAppendsDeviceArgumentWhenProvided() throws {
        let workerDir = folder.appendingPathComponent("npu-worker-device")
        #if os(Windows)
        let binDir = workerDir.appendingPathComponent(".venv/Scripts")
        let pythonName = "python.exe"
        #else
        let binDir = workerDir.appendingPathComponent(".venv/bin")
        let pythonName = "python"
        #endif
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let python = binDir.appendingPathComponent(pythonName)
        try Self.writeStubExecutable(to: python)
        let script = workerDir.appendingPathComponent("digup_npu_worker.py")
        try Data("print('ok')\n".utf8).write(to: script)
        let model = folder.appendingPathComponent("intel-npu")
        let cache = folder.appendingPathComponent("cache")

        let gpuConfig = try WorkerConfig.intelNPU(workerDir, model: model, cacheDir: cache, device: "GPU")
        #expect(gpuConfig.arguments == ["-I", "-u", script.path, "--model", model.path, "--cache-dir", cache.path, "--device", "GPU"])

        let blankDeviceConfig = try WorkerConfig.intelNPU(workerDir, model: model, cacheDir: cache, device: "   ")
        #expect(blankDeviceConfig.arguments == ["-I", "-u", script.path, "--model", model.path, "--cache-dir", cache.path])
    }

    @Test func cachedStagesSupportsGPUClCacheAndNumberedFoldersWhileKeepingNPUStrict() throws {
        let indexDir = folder.appendingPathComponent("cache-gpu-test")
        let cacheDir = IntelNPU.cacheDirectory(in: indexDir)
        let rev = String(ModelFiles.IntelNPU.revision.prefix(12))

        // GPU stages: .cl_cache in GPU, .blob in GPU_0, .cl_cache in GPU_1, empty file in GPU-audio_text_250.
        let gpuQ32 = cacheDir.appendingPathComponent("\(rev)-GPU-text_q32")
        let gpu0Vis = cacheDir.appendingPathComponent("\(rev)-GPU_0-vision_140")
        let gpu1Aud = cacheDir.appendingPathComponent("\(rev)-GPU_1-audio_10s")
        let gpuEmpty = cacheDir.appendingPathComponent("\(rev)-GPU-audio_text_250")
        // NPU stages: .blob in NPU_0 (valid), .cl_cache ONLY in NPU (must NOT count for NPU!).
        let npu0D256 = cacheDir.appendingPathComponent("\(rev)-NPU_0-text_d256")
        let npuClOnly = cacheDir.appendingPathComponent("\(rev)-NPU-audio_10s")

        for dir in [gpuQ32, gpu0Vis, gpu1Aud, gpuEmpty, npu0D256, npuClOnly] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data(repeating: 0x11, count: 512).write(to: gpuQ32.appendingPathComponent("kernel.cl_cache"))
        try Data(repeating: 0x22, count: 1024).write(to: gpu0Vis.appendingPathComponent("compiled.blob"))
        try Data(repeating: 0x33, count: 256).write(to: gpu1Aud.appendingPathComponent("kernel.cl_cache"))
        try Data().write(to: gpuEmpty.appendingPathComponent("empty.cl_cache"))
        try Data(repeating: 0x44, count: 2048).write(to: npu0D256.appendingPathComponent("graph.blob"))
        try Data(repeating: 0x55, count: 128).write(to: npuClOnly.appendingPathComponent("kernel.cl_cache"))

        let allGPU = IntelNPU.cachedStages(in: indexDir, device: "GPU")
        #expect(allGPU.stages == ["text_q32", "vision_140", "audio_10s"])
        #expect(allGPU.bytes == 512 + 1024 + 256)

        // Explicit indexed GPU.0 matches only GPU_0, not GPU or GPU_1.
        let gpu0Only = IntelNPU.cachedStages(in: indexDir, device: "GPU.0")
        #expect(gpu0Only.stages == ["vision_140"])
        #expect(gpu0Only.bytes == 1024)

        // NPU recognizes NPU_0 .blob, but strictly rejects .cl_cache-only directories.
        let npuResult = IntelNPU.cachedStages(in: indexDir, device: "NPU")
        #expect(npuResult.stages == ["text_d256"])
        #expect(npuResult.bytes == 2048 + 128)
    }

    @Test func probeResultDecodesDualFieldsAndLegacyJSON() throws {
        let dualJSON = Data("""
            {
              "available": true,
              "devices": ["CPU", "GPU.0", "NPU"],
              "npu_available": false,
              "npu_name": null,
              "npu_arch": null,
              "gpu_available": true,
              "gpu_device": "GPU.0",
              "gpu_name": "Intel(R) Arc(TM) Graphics (iGPU)",
              "gpu_arch": "GPU:vendor=0x8086 arch=12.71.4",
              "gpu_type": "INTEGRATED",
              "gpu_total_mem_bytes": 17179869184,
              "gpu_error": null,
              "openvino_version": "2026.4.0",
              "error": "NPU not present"
            }
            """.utf8)
        let dual = try JSONDecoder().decode(IntelNPU.ProbeResult.self, from: dualJSON)
        #expect(dual.available == true)
        #expect(dual.npuAvailable == false)
        #expect(dual.gpuAvailable == true)
        #expect(dual.gpuDevice == "GPU.0")
        #expect(dual.gpuName == "Intel(R) Arc(TM) Graphics (iGPU)")
        #expect(dual.gpuArch == "GPU:vendor=0x8086 arch=12.71.4")
        #expect(dual.gpuType == "INTEGRATED")
        #expect(dual.gpuTotalMemBytes == 17_179_869_184)
        #expect(dual.gpuError == nil)
        #expect(dual.openvinoVersion == "2026.4.0")

        // Legacy worker JSON without npu_available/gpu_available stays backwards-compatible.
        let legacyJSON = Data("""
            {"available": true, "devices": ["NPU"], "npu_name": "Intel AI Boost"}
            """.utf8)
        let legacy = try JSONDecoder().decode(IntelNPU.ProbeResult.self, from: legacyJSON)
        #expect(legacy.available == true)
        #expect(legacy.npuAvailable == true)
        #expect(legacy.gpuAvailable == false)
        #expect(legacy.gpuDevice == nil)
    }

    #if !os(Windows)
    @Test func probeForwardsDeviceArgumentToWorker() throws {
        let probeDir = folder.appendingPathComponent("probe-device-arg")
        let binDir = probeDir.appendingPathComponent(".venv/bin")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try Data("# stub\n".utf8).write(to: probeDir.appendingPathComponent("digup_npu_worker.py"))
        let stubPython = binDir.appendingPathComponent("python")
        try Data("""
            #!/bin/sh
            seen=""
            prev=""
            for arg in "$@"; do
              if [ "$prev" = "--device" ]; then seen="$arg"; fi
              prev="$arg"
            done
            printf '{"available":true,"devices":["GPU"],"npu_available":false,"gpu_available":true,"gpu_device":"%s","gpu_name":"Intel Arc"}\n' "$seen"
            """.utf8).write(to: stubPython)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubPython.path)

        let res = IntelNPU.probe(workerDir: probeDir, environment: [:], timeout: 5.0, device: "AUTO")
        #expect(res.available == true)
        #expect(res.gpuAvailable == true)
        #expect(res.npuAvailable == false)
        #expect(res.gpuDevice == "AUTO")
    }
    #endif

    @Test func measuredCostsPersistsIntelGpuBenchmarkAndSanitizesNonFinite() throws {
        let costDir = folder.appendingPathComponent("intel-gpu-costs")
        var speed = MeasuredCosts.Speed(embedding: 1, ocr: 1, kinds: ["image": 0.5], device: "intel-gpu")
        speed.intelGpuChecked = true
        speed.intelGpuRuntime = IntelNPU.modelInfo.runtime
        speed.benchmark = MeasuredCosts.Benchmark(
            measuredAt: 1_760_000_000,
            intelGpu: .init(text: 0.042, picture: 0.310, frame: 0.175, screen: 0.650, sound: 0.210, load: 1.9),
            cpu: .init(text: 0.500, picture: 2.100, frame: 1.200, screen: 4.500, sound: 3.100, load: 4.0),
            intelGpuAgreement: 0.996
        )
        MeasuredCosts.setSpeed(speed, in: costDir, forgetTallies: true)

        let loaded = MeasuredCosts.load(from: costDir)
        #expect(loaded.speed?.device == "intel-gpu")
        #expect(loaded.speed?.intelGpuChecked == true)
        #expect(loaded.speed?.intelGpuRuntime == IntelNPU.modelInfo.runtime)
        #expect(loaded.speed?.benchmark?.intelGpu?.picture == 0.310)
        #expect(loaded.speed?.benchmark?.intelGpuAgreement == 0.996)

        // Non-finite intelGpu values are sanitized on encode so JSONEncoder never fails.
        var dirty = speed
        dirty.benchmark = MeasuredCosts.Benchmark(
            measuredAt: 1_760_000_000,
            intelGpu: .init(text: .nan, picture: .infinity, frame: -1, screen: 0.5, sound: 0.2, load: 1.0),
            intelGpuAgreement: .nan
        )
        MeasuredCosts.setSpeed(dirty, in: costDir)
        let cleaned = MeasuredCosts.load(from: costDir)
        #expect(cleaned.speed?.benchmark?.intelGpu?.text == 0)
        #expect(cleaned.speed?.benchmark?.intelGpu?.picture == 0)
        #expect(cleaned.speed?.benchmark?.intelGpu?.frame == 0)
        #expect(cleaned.speed?.benchmark?.intelGpu?.screen == 0.5)
        #expect(cleaned.speed?.benchmark?.intelGpuAgreement == nil)
    }

    @Test func bootstrapPackageBoundsMatchPyproject() {
        #expect(IntelNPUBootstrap.packages == [
            "openvino>=2026.4.0,<2028.0",
            "tokenizers>=0.20,<1.0",
            "numpy>=2.0,<3.0",
            "pillow>=10.4,<15.0",
        ])
    }

    #if canImport(FoundationNetworking)
    @Test func sharedSessionRouterDeniesRedirectWhenHandlerMissingAndCleansUpOnComplete() throws {
        let router = SharedSessionRouter.shared
        let url = URL(string: "https://example.invalid/model.bin")!
        let dummyTask = router.session.dataTask(with: URLRequest(url: url))
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": "https://cdn.example.invalid/model.bin"]
        ))
        let newReq = URLRequest(url: URL(string: "https://cdn.example.invalid/model.bin")!)

        // Unregistered task redirect MUST return nil (never follow redirect for an unknown/cancelled task).
        var redirectedRequest: URLRequest? = newReq
        router.urlSession(router.session, task: dummyTask, willPerformHTTPRedirection: response, newRequest: newReq) { req in
            redirectedRequest = req
        }
        #expect(redirectedRequest == nil)

        // Registered fetcher that is cancelled remains registered until didCompleteWithError cleans up.
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() { lock.withLock { value = true } }
            func get() -> Bool { lock.withLock { value } }
        }
        let doneCalled = Flag()
        let file = ModelFiles.File(
            name: "cancel-test.bin",
            bytes: 128,
            sha256: String(repeating: "0", count: 64),
            directURL: url
        )
        let fetcher = FileFetcher(
            file: file,
            folder: folder,
            progress: { _ in },
            waiting: {},
            done: { _ in doneCalled.set() }
        )
        router.register(fetcher, for: dummyTask)
        fetcher.cancel()
        #expect(router.hasHandler(for: dummyTask) == true)

        // Redirect on cancelled registered fetcher also returns nil.
        redirectedRequest = newReq
        router.urlSession(router.session, task: dummyTask, willPerformHTTPRedirection: response, newRequest: newReq) { req in
            redirectedRequest = req
        }
        #expect(redirectedRequest == nil)

        // didCompleteWithError unregisters the handler, runs cleanup, and suppresses `done`.
        router.urlSession(router.session, task: dummyTask, didCompleteWithError: URLError(.cancelled))
        #expect(router.hasHandler(for: dummyTask) == false)
        #expect(doneCalled.get() == false)
    }
    #endif

    @Test func normalizePathForComparisonHandlesWindowsVariants() {
        let a = IntelNPU.normalizePathForComparison(#"C:\Users\Alex\AppData\Local\DigUp\npu-worker\"#, isWindows: true)
        let b = IntelNPU.normalizePathForComparison("/c:/users/alex/appdata/local/digup/npu-worker", isWindows: true)
        let c = IntelNPU.normalizePathForComparison(#"\\?\C:\Users\Alex\AppData\Local\DigUp\npu-worker"#, isWindows: true)
        let d = IntelNPU.normalizePathForComparison(#"\C:\Users\Alex\AppData\Local\DigUp\npu-worker/"#, isWindows: true)
        #expect(a == "c:/users/alex/appdata/local/digup/npu-worker")
        #expect(a == b)
        #expect(a == c)
        #expect(a == d)

        let root = IntelNPU.normalizePathForComparison(#"C:\"#, isWindows: true)
        #expect(root == "c:/")
        let unc = IntelNPU.normalizePathForComparison(#"\\?\UNC\Server\Share\DigUp\"#, isWindows: true)
        #expect(unc == "//server/share/digup")
    }

    @Test func resolveWorkerScriptPrefersBundledAndSyncsManagedDirectory() throws {
        let bundledDir = folder.appendingPathComponent("bundled-npu-worker")
        let managedDir = folder.appendingPathComponent("managed-npu-worker")
        let customDir = folder.appendingPathComponent("custom-npu-worker")
        try FileManager.default.createDirectory(at: bundledDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: managedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: customDir, withIntermediateDirectories: true)

        let bundledScript = bundledDir.appendingPathComponent("digup_npu_worker.py")
        let managedScript = managedDir.appendingPathComponent("digup_npu_worker.py")
        let customScript = customDir.appendingPathComponent("digup_npu_worker.py")
        try Data("# fresh-v2\n".utf8).write(to: bundledScript)
        try Data("# stale-v1\n".utf8).write(to: managedScript)
        try Data("# custom-v1\n".utf8).write(to: customScript)

        let env = ["DIGUP_NPU_WORKER_DIR": bundledDir.path]

        // Managed directory runs bundled script directly AND syncs its local copy so manual CLI stays fresh.
        let resolvedManaged = IntelNPU.resolveWorkerScript(
            in: managedDir,
            environment: env,
            managedDirectory: managedDir
        )
        #expect(resolvedManaged != nil)
        #expect(IntelNPU.samePath(resolvedManaged!, bundledScript))
        #expect(try String(contentsOf: managedScript, encoding: .utf8) == "# fresh-v2\n")

        // Even when the managed directory script is missing entirely, bundled script still resolves and repopulates it.
        try FileManager.default.removeItem(at: managedScript)
        let repopulated = IntelNPU.resolveWorkerScript(
            in: managedDir,
            environment: env,
            managedDirectory: managedDir
        )
        #expect(repopulated != nil)
        #expect(IntelNPU.samePath(repopulated!, bundledScript))
        #expect(try String(contentsOf: managedScript, encoding: .utf8) == "# fresh-v2\n")

        // Non-managed custom directory keeps using its own script untouched.
        let resolvedCustom = IntelNPU.resolveWorkerScript(
            in: customDir,
            environment: env,
            managedDirectory: managedDir
        )
        #expect(resolvedCustom != nil)
        #expect(IntelNPU.samePath(resolvedCustom!, customScript))
        #expect(try String(contentsOf: customScript, encoding: .utf8) == "# custom-v1\n")
    }

    @Test func resolveWorkerScriptReadOnlyDoesNotSyncOrCreateLock() throws {
        let bundledDir = folder.appendingPathComponent("ro-bundled-worker")
        let managedDir = folder.appendingPathComponent("ro-managed-worker")
        try FileManager.default.createDirectory(at: bundledDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: managedDir, withIntermediateDirectories: true)

        let bundledScript = bundledDir.appendingPathComponent("digup_npu_worker.py")
        let managedScript = managedDir.appendingPathComponent("digup_npu_worker.py")
        let lockFile = managedDir.appendingPathComponent(".bootstrap.lock")
        try Data("# bundled-v2\n".utf8).write(to: bundledScript)
        try Data("# managed-v1\n".utf8).write(to: managedScript)

        let resolved = IntelNPU.resolveWorkerScript(
            in: managedDir,
            environment: ["DIGUP_NPU_WORKER_DIR": bundledDir.path],
            managedDirectory: managedDir,
            allowSync: false
        )
        #expect(resolved != nil)
        #expect(IntelNPU.samePath(resolved!, bundledScript))
        #expect(try String(contentsOf: managedScript, encoding: .utf8) == "# managed-v1\n")
        #expect(!FileManager.default.fileExists(atPath: lockFile.path))
    }

    @Test func cwdWorkerIsIgnoredByDefaultAndOptInFollowsInstalledDirectory() throws {
        let untrustedCWD = folder.appendingPathComponent("untrusted-cwd")
        let cwdWorkerDir = untrustedCWD.appendingPathComponent("worker/intel-npu")
        try FileManager.default.createDirectory(at: cwdWorkerDir, withIntermediateDirectories: true)
        let hijackScript = cwdWorkerDir.appendingPathComponent("digup_npu_worker.py")
        try Data("# untrusted\n".utf8).write(to: hijackScript)

        // Default environment must ignore <cwd>/worker/intel-npu completely.
        let defaultCandidates = IntelNPU.candidateWorkerDirectories(environment: [:], currentDirectory: untrustedCWD.path)
        #expect(!defaultCandidates.contains { IntelNPU.samePath($0, cwdWorkerDir) })
        let defaultBundled = IntelNPU.bundledWorkerScript(
            environment: [:],
            excluding: IntelNPU.installedWorkerDirectory,
            currentDirectory: untrustedCWD.path
        )
        if let defaultBundled {
            #expect(!IntelNPU.samePath(defaultBundled, hijackScript))
        }

        // Explicit opt-in places <cwd>/worker/intel-npu strictly AFTER installedWorkerDirectory.
        let optInEnv = ["DIGUP_NPU_ALLOW_CWD_WORKER": "1"]
        let optInCandidates = IntelNPU.candidateWorkerDirectories(environment: optInEnv, currentDirectory: untrustedCWD.path)
        let installedIdx = try #require(optInCandidates.firstIndex { IntelNPU.samePath($0, IntelNPU.installedWorkerDirectory) })
        let cwdIdx = try #require(optInCandidates.firstIndex { IntelNPU.samePath($0, cwdWorkerDir) })
        #expect(cwdIdx > installedIdx)
    }
}
