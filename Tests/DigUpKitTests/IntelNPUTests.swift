import Foundation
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
        try Data("#!/bin/sh\n".utf8).write(to: python)
        #if !os(Windows)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        #endif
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
        try FileManager.default.createDirectory(at: venvPy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: basePy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: venvPy)
        try Data("#!/bin/sh\n".utf8).write(to: basePy)
        #if !os(Windows)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: venvPy.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: basePy.path)
        #endif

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
        try Data("#!/bin/sh\n".utf8).write(to: python)
        #if !os(Windows)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        #endif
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
        let binDir = folder.appendingPathComponent("quoted bin")
        let fakeDirTool = folder.appendingPathComponent("dir-collision/mytool")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeDirTool, withIntermediateDirectories: true)
        let realTool = binDir.appendingPathComponent("mytool")
        try Data("#!/bin/sh\n".utf8).write(to: realTool)
        #if !os(Windows)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: realTool.path)
        #endif

        // Case-insensitive Path lookup with empty PATH, quoted folder, and colliding directory earlier on Path.
        let winEnv = [
            "PATH": "",
            "Path": "\"\(folder.appendingPathComponent("dir-collision").path)\";\"\(binDir.path)\"",
        ]
        let found = IntelNPUBootstrap.findOnPath("mytool", environment: winEnv, isWindows: true)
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
    #endif
}
