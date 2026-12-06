import Foundation
import Testing
@testable import DigUpKit

/// Intel NPU detection, LiteRT-LM model selection, worker config, and cost tracking.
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
        #expect(ModelFiles.IntelNPU.textFiles.count == 7)
        #expect(ModelFiles.IntelNPU.visionFiles.count == 3)
        #expect(ModelFiles.IntelNPU.audioFiles.count == 2)
        for file in ModelFiles.IntelNPU.all {
            #expect(file.sha256.count == 64)
            #expect(file.name.hasPrefix("intel-npu/"))
            #expect(file.url.absoluteString.hasPrefix("https://huggingface.co/arankays/embeddinggemma-2-"))
        }

        let modelsDir = folder.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        #expect(ModelFiles.IntelNPU.locate(in: [modelsDir], environment: [:]) == nil)

        let npuDir = modelsDir.appendingPathComponent(ModelFiles.IntelNPU.folderName)
        try FileManager.default.createDirectory(at: npuDir, withIntermediateDirectories: true)
        for file in ModelFiles.IntelNPU.textFiles {
            try Data("stub".utf8).write(to: modelsDir.appendingPathComponent(file.name))
        }
        // Text-only locate succeeds once text files exist, while full locate waits for vision+audio.
        #expect(ModelFiles.IntelNPU.locate(in: [modelsDir], textOnly: true, environment: [:])?.path == npuDir.path)
        #expect(ModelFiles.IntelNPU.locate(in: [modelsDir], textOnly: false, environment: [:]) == nil)

        for file in ModelFiles.IntelNPU.visionFiles + ModelFiles.IntelNPU.audioFiles {
            try Data("stub".utf8).write(to: modelsDir.appendingPathComponent(file.name))
        }
        #expect(ModelFiles.IntelNPU.locate(in: [modelsDir], textOnly: false, environment: [:])?.path == npuDir.path)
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
        #expect(config.arguments == ["-I", script.path, "--model", model.path, "--cache-dir", cache.path])
        #expect(IntelNPU.workerDirectory(environment: ["DIGUP_NPU_WORKER_DIR": workerDir.path])?.path == workerDir.path)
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

    @Test func benchmarkRoundTripsAndCacheInspectionCountsBlobs() throws {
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
        try FileManager.default.createDirectory(at: q32Dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: visDir, withIntermediateDirectories: true)
        try Data(repeating: 0xAA, count: 1024).write(to: q32Dir.appendingPathComponent("graph.blob"))
        try Data(repeating: 0xBB, count: 2048).write(to: visDir.appendingPathComponent("graph.blob"))

        let cached = IntelNPU.cachedStages(in: folder)
        #expect(cached.stages == ["text_q32", "vision_140"])
        #expect(cached.bytes == 3072)
    }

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
}
