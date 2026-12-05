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

    @Test func selectsAndLocatesLiteRTModelFiles() throws {
        #expect(ModelFiles.IntelNPU.file(for: .pantherLake, environment: [:]) == ModelFiles.IntelNPU.pantherLake)
        #expect(ModelFiles.IntelNPU.file(for: .lunarLake, environment: [:]) == ModelFiles.IntelNPU.uncompiled)
        #expect(ModelFiles.IntelNPU.file(for: .lunarLake, environment: ["DIGUP_NPU_MODEL": "ptl"]) == ModelFiles.IntelNPU.pantherLake)
        #expect(ModelFiles.IntelNPU.pantherLake.url.absoluteString.contains("litert-community/embeddinggemma-2-740m-litert-lm"))

        let modelsDir = folder.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        #expect(ModelFiles.IntelNPU.locate(in: [modelsDir], preferred: .pantherLake, environment: [:]) == nil)

        let uncompiled = modelsDir.appendingPathComponent(ModelFiles.IntelNPU.uncompiled.name)
        try Data("stub".utf8).write(to: uncompiled)
        // Falls back to the available bundle when the preferred one isn't present.
        #expect(ModelFiles.IntelNPU.locate(in: [modelsDir], preferred: .pantherLake, environment: [:])?.path == uncompiled.path)

        let ptl = modelsDir.appendingPathComponent(ModelFiles.IntelNPU.pantherLake.name)
        try Data("stub-ptl".utf8).write(to: ptl)
        #expect(ModelFiles.IntelNPU.locate(in: [modelsDir], preferred: .pantherLake, environment: [:])?.path == ptl.path)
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
        let model = folder.appendingPathComponent("model.litertlm")
        let cache = folder.appendingPathComponent("cache")

        let config = try WorkerConfig.intelNPU(workerDir, model: model, cacheDir: cache, dispatchLibDir: "/tmp/dispatch")
        #expect(config.executable.path == python.path)
        #expect(config.arguments == ["-I", script.path, "--model", model.path, "--cache-dir", cache.path,
                                     "--dispatch-lib-dir", "/tmp/dispatch"])
        #expect(IntelNPU.workerDirectory(environment: ["DIGUP_NPU_WORKER_DIR": workerDir.path])?.path == workerDir.path)
    }

    @Test func measuredCostsPersistsNPUDevice() {
        var speed = MeasuredCosts.Speed(embedding: 1, ocr: 1, kinds: ["image": 0.4], device: "npu")
        speed.checks = 1
        MeasuredCosts.setSpeed(speed, in: folder, forgetTallies: true)
        let loaded = MeasuredCosts.load(from: folder)
        #expect(loaded.speed?.device == "npu")
        #expect(loaded.speed?.kinds?["image"] == 0.4)
    }

    @Test func bootstrapMetadataAndExistingWorkerFastPath() throws {
        #expect(IntelNPUBootstrap.UV.windowsX64.sha256.count == 64)
        #expect(IntelNPUBootstrap.UV.linuxX64.sha256.count == 64)
        #expect(IntelNPUBootstrap.UV.windowsX64.url.absoluteString.contains("astral-sh/uv"))
        #expect(IntelNPUBootstrap.UV.linuxX64.url.absoluteString.contains("astral-sh/uv"))

        // An already-bootstrapped worker directory returns immediately without hitting the network.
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
    }
}
