import DigUpKit
import Foundation
import LlamaRuntime
#if os(Windows)
import WinSDK
#elseif canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// `digup doctor [--json] [--fast] [--index DIR] [--models DIR] [--logs DIR]`: one-shot diagnostic and performance
/// snapshot covering hardware/NPU probe, models, OpenVINO NPU blob cache, ffmpeg, main & code index health/breakdown,
/// disk space, structured health checks, saved benchmarks, measured real-world indexing costs, and recent log tails.
func doctor(_ args: Arguments) throws {
    let jsonMode = args.flags.contains("--json")
    if jsonMode { ProtocolOutput.isolate() }

    let env = ProcessInfo.processInfo.environment
    let indexFolder = args.indexFolder
    let modelsFolder = args.values["--models"].map(Arguments.folderURL)
        ?? IntelNPUBootstrap.envValue("DIGUP_MODELS", in: env)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : Arguments.folderURL($0) }
        ?? ModelFiles.installed
    let logsFolder = args.values["--logs"].map(Arguments.folderURL)
        ?? defaultLogsFolder(indexFolder: indexFolder, environment: env)
    let fastMode = args.flags.contains("--fast")
    let fm = FileManager.default

    let costs = MeasuredCosts.load(from: indexFolder)
    let forcedDevice = validatedForcedDevice(environment: env)
    #if os(macOS)
    let llamaHasGPU: Bool? = fastMode ? nil : LlamaEmbedder.hasGPU
    let reportedHasGPU = llamaHasGPU ?? (costs.speed?.benchmark?.gpu != nil || costs.speed?.device == "gpu")
    let vulkanGPUs: [[String: Any]] = []
    let skippedIntelVulkanGPUs: [String] = []
    #else
    let hasVulkanHardware = IntelNPU.hasVulkanGPUHardware(environment: env)
    let llamaHasGPU: Bool? = fastMode ? nil : LlamaEmbedder.hasGPU
    let reportedHasGPU = llamaHasGPU
        ?? (hasVulkanHardware && (costs.speed == nil || costs.speed?.benchmark?.gpu != nil || costs.speed?.device == "gpu"))
    let vulkanGPUs: [[String: Any]] = fastMode ? [] : LlamaEmbedder.vulkanGPUs.map { gpu in
        var entry: [String: Any] = [
            "name": gpu.name,
            "vendor": gpu.vendor,
            "is_discrete": gpu.isDiscrete,
            "memory_bytes": Int64(clamping: gpu.memoryBytes),
        ]
        if let pci = gpu.pciID { entry["pci_id"] = pci }
        return entry
    }
    let skippedIntelVulkanGPUs: [String] = fastMode ? [] : LlamaEmbedder.skippedIntelVulkanGPUs
    #endif
    let activeDevice = forcedDevice ?? costs.speed?.device
        ?? (openVINOTarget == .npu ? "npu"
            : openVINOTarget == .gpu ? "intel-gpu"
            : ((!LlamaEmbedder.cpuOnly && reportedHasGPU) ? "gpu" : "cpu"))

    // 1. Intel NPU & Intel GPU hardware + permission diagnostics + dual OpenVINO probe + worker bootstrap status
    let detectedNPU = IntelNPU.detect(environment: env)
    let npuAccessError = detectedNPU == nil ? IntelNPU.accessError(environment: env) : nil
    let detectedIntelGPU = IntelNPU.detectGPU(environment: env)
    let gpuAccessError = detectedIntelGPU == nil ? IntelNPU.gpuAccessError(environment: env) : nil
    let workerDir = IntelNPU.workerDirectory(environment: env)
    let workerPython = workerDir.flatMap { IntelNPU.pythonExecutable(in: $0, environment: env) }
    let managedWorkerDir = IntelNPU.installedWorkerDirectory
    let stampFile = managedWorkerDir.appendingPathComponent(".ready")
    let installedStamp = (try? String(contentsOf: stampFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    let scriptSyncNeeded = (workerDir == nil || IntelNPU.samePath(workerDir!, managedWorkerDir))
        && IntelNPU.scriptSyncNeeded(in: managedWorkerDir, environment: env)
    let shouldProbeOpenVINO = !fastMode && workerPython != nil
        && (detectedNPU != nil || detectedIntelGPU != nil || activeDevice == "npu" || activeDevice == "intel-gpu")
    let probe: IntelNPU.ProbeResult? = shouldProbeOpenVINO
        ? IntelNPU.probe(workerDir: workerDir, environment: env, timeout: 25, device: "AUTO", allowSync: false)
        : nil

    // 2. Models & OpenVINO compilation caches (NPU & Intel GPU)
    func modelGroup(_ files: [ModelFiles.File]) -> (dict: [String: Any], complete: Bool, missing: [String]) {
        var present = 0
        var missingNames: [String] = []
        var partialNames: [String] = []
        var bytesOnDisk: Int64 = 0
        let expectedBytes = files.reduce(Int64(0)) { $0 + $1.bytes }
        for file in files {
            let final = modelsFolder.appendingPathComponent(file.name)
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: final.path, isDirectory: &isDir) && !isDir.boolValue
            let size = exists ? FileFetcher.size(of: final) : 0
            if exists && size == file.bytes {
                present += 1
                bytesOnDisk += size
            } else {
                missingNames.append(file.name)
                let partial = modelsFolder.appendingPathComponent(file.name + ".partial")
                let pSize = FileFetcher.size(of: partial)
                if pSize > 0 {
                    partialNames.append("\(file.name) (\(pSize)/\(file.bytes) B)")
                    bytesOnDisk += pSize
                }
            }
        }
        let dict: [String: Any] = [
            "present": present,
            "total": files.count,
            "complete": missingNames.isEmpty,
            "bytes": bytesOnDisk,
            "expected_bytes": expectedBytes,
            "missing": missingNames,
            "partial": partialNames,
        ]
        return (dict, missingNames.isEmpty, missingNames)
    }
    let ggufModelsResult = modelGroup(ModelFiles.all)
    let npuModelsResult = modelGroup(ModelFiles.IntelNPU.all)
    let ggufModels = ggufModelsResult.dict
    let npuModels = npuModelsResult.dict
    let npuCache = IntelNPU.cachedStages(in: indexFolder, device: "NPU")
    let missingStages = IntelNPU.expectedCacheStages.filter { !npuCache.stages.contains($0) }
    let intelGPUCache = IntelNPU.cachedStages(in: indexFolder, device: probe?.gpuDevice ?? "GPU")
    let missingIntelGPUStages = IntelNPU.expectedCacheStages.filter { !intelGPUCache.stages.contains($0) }

    // 3. Main & code index health, breakdown, storage, & failed files (strictly read-only; never mutates corrupt/empty DBs)
    struct InspectedIndex {
        var dict: [String: Any]
        var exists: Bool
        var error: String?
        var files: Int
        var searchable: Int
        var failed: Int
        var vectors: Int
    }

    func inspectIndex(fileName: String) -> InspectedIndex {
        let dbURL = indexFolder.appendingPathComponent(fileName)
        guard fm.fileExists(atPath: dbURL.path) else {
            return InspectedIndex(
                dict: [
                    "folder": indexFolder.path,
                    "file": dbURL.path,
                    "exists": false,
                ],
                exists: false, error: nil, files: 0, searchable: 0, failed: 0, vectors: 0
            )
        }
        let mainFileBytes = FileFetcher.size(of: dbURL)
        let dbBytes = ["", "-wal", "-shm"].reduce(Int64(0)) { sum, suffix in
            sum + FileFetcher.size(of: URL(fileURLWithPath: dbURL.path + suffix))
        }
        guard mainFileBytes > 0 else {
            let msg = "index database is empty (0 bytes)"
            return InspectedIndex(
                dict: [
                    "folder": indexFolder.path,
                    "file": dbURL.path,
                    "exists": true,
                    "bytes": dbBytes,
                    "error": msg,
                ],
                exists: true, error: msg, files: 0, searchable: 0, failed: 0, vectors: 0
            )
        }
        do {
            let store = try IndexStore(directory: indexFolder, file: fileName, readOnly: true)
            let counts = try store.counts()
            let failed = (try? store.failedFiles(limit: 15)) ?? []
            let breakdown = (try? store.breakdown()) ?? []
            let storage = try? store.storageStats()
            var totalFiles = 0, searchable = 0, pending = 0, failedCount = 0, skipped = 0
            var byKind: [String: [String: Int]] = [:]
            for (kind, states) in counts.byKindAndState {
                byKind[kind] = states
                for (state, count) in states {
                    totalFiles += count
                    if state == "done" || state == "partial" { searchable += count }
                    if state == "pending" { pending += count }
                    if state == "failed" { failedCount += count }
                    if state == "skipped" { skipped += count }
                }
            }
            var dict: [String: Any] = [
                "folder": indexFolder.path,
                "file": dbURL.path,
                "exists": true,
                "bytes": dbBytes,
                "files": totalFiles,
                "searchable": searchable,
                "pending": pending,
                "failed": failedCount,
                "skipped": skipped,
                "vectors": counts.vectors,
                "segments": counts.segments,
                "unfinished_files": counts.unfinished,
                "unfinished_units": counts.left,
                "vector_source": (try? store.meta("vector_source")) ?? "",
                "by_kind": byKind,
                "breakdown": kindBreakdownJSON(breakdown),
                "failed_files": failed.map { item -> [String: Any] in
                    [
                        "path": item.path,
                        "name": URL(fileURLWithPath: item.path).lastPathComponent,
                        "kind": item.kind.rawValue,
                        "detail": item.detail ?? "",
                    ]
                },
            ]
            if let storage {
                dict["storage"] = storageStatsJSON(storage)
            }
            return InspectedIndex(
                dict: dict, exists: true, error: nil,
                files: totalFiles, searchable: searchable, failed: failedCount, vectors: counts.vectors
            )
        } catch {
            return InspectedIndex(
                dict: [
                    "folder": indexFolder.path,
                    "file": dbURL.path,
                    "exists": true,
                    "bytes": dbBytes,
                    "error": "\(error)",
                ],
                exists: true, error: "\(error)", files: 0, searchable: 0, failed: 0, vectors: 0
            )
        }
    }

    var mainInspected = inspectIndex(fileName: IndexStore.mainFile)
    if let stopped = StoppedFile.peek(from: indexFolder) {
        mainInspected.dict["stopped_file"] = ["path": stopped.path ?? "", "why": stopped.why]
    }
    let codeInspected = inspectIndex(fileName: IndexStore.codeFile)
    let indexInfo = mainInspected.dict
    let codeIndexInfo = codeInspected.dict
    let diskFreeBytes = freeDiskBytes(at: indexFolder)

    // 4. Performance: saved benchmark + real-world tallies
    var perfInfo: [String: Any] = [
        "device": costs.speed?.device ?? activeDevice,
        "checks": costs.speed?.checks ?? 0,
        "doubtful": costs.speed?.doubtful ?? false,
        "npu_checked": costs.speed?.npuChecked ?? false,
        "npu_runtime": costs.speed?.npuRuntime ?? "",
        "intel_gpu_checked": costs.speed?.intelGpuChecked ?? false,
        "intel_gpu_runtime": costs.speed?.intelGpuRuntime ?? "",
    ]
    if let bench = costs.speed?.benchmark {
        func safeMS(_ seconds: Double) -> Int {
            seconds.isFinite ? Int((seconds * 1000).rounded()) : 0
        }
        func deviceDict(_ d: MeasuredCosts.DeviceBenchmark?) -> Any {
            guard let d else { return NSNull() }
            return [
                "text_ms": safeMS(d.text),
                "picture_ms": safeMS(d.picture),
                "frame_ms": safeMS(d.frame),
                "screen_ms": safeMS(d.screen),
                "sound_ms": safeMS(d.sound),
                "load_s": d.load.isFinite ? (d.load * 100).rounded() / 100 : 0,
            ]
        }
        var bDict: [String: Any] = ["measured_at": bench.measuredAt.isFinite ? bench.measuredAt : 0]
        if bench.npu != nil { bDict["npu"] = deviceDict(bench.npu) }
        if bench.intelGpu != nil { bDict["intel_gpu"] = deviceDict(bench.intelGpu) }
        if bench.gpu != nil { bDict["gpu"] = deviceDict(bench.gpu) }
        if bench.cpu != nil { bDict["cpu"] = deviceDict(bench.cpu) }
        if let a = bench.npuAgreement, a.isFinite { bDict["npu_agreement"] = a }
        if let a = bench.intelGpuAgreement, a.isFinite { bDict["intel_gpu_agreement"] = a }
        if let a = bench.gpuAgreement, a.isFinite { bDict["gpu_agreement"] = a }
        perfInfo["benchmark"] = bDict
    }
    var talliesInfo: [String: Any] = [:]
    for (name, tally) in costs.tallies where tally.units > 0 && tally.units.isFinite && tally.seconds.isFinite {
        talliesInfo[name] = [
            "units": (tally.units * 10).rounded() / 10,
            "seconds": (tally.seconds * 100).rounded() / 100,
            "ms_per_unit": Int((tally.seconds / tally.units * 1000).rounded()),
        ]
    }
    perfInfo["tallies"] = talliesInfo
    if let pace = costs.pace, pace.isFinite { perfInfo["pace"] = (pace * 100).rounded() / 100 }

    // 5. Log tails (bounded window, dropping truncated first line)
    #if os(macOS)
    let logSources: [(String, URL)] = [
        ("app.log", indexFolder.appendingPathComponent("app.log")),
        ("indexer.log", indexFolder.appendingPathComponent("indexer.log")),
        ("worker.log", indexFolder.appendingPathComponent("worker.log")),
        ("worker-query.log", indexFolder.appendingPathComponent("worker-query.log")),
        ("index.log", logsFolder.appendingPathComponent("index.log")),
        ("search.log", logsFolder.appendingPathComponent("search.log")),
        ("speed.log", logsFolder.appendingPathComponent("speed.log")),
        ("model.log", logsFolder.appendingPathComponent("model.log")),
    ]
    #else
    let logSources: [(String, URL)] = [
        ("worker.log", indexFolder.appendingPathComponent("worker.log")),
        ("worker-query.log", indexFolder.appendingPathComponent("worker-query.log")),
        ("index.log", logsFolder.appendingPathComponent("index.log")),
        ("search.log", logsFolder.appendingPathComponent("search.log")),
        ("speed.log", logsFolder.appendingPathComponent("speed.log")),
        ("model.log", logsFolder.appendingPathComponent("model.log")),
    ]
    #endif
    var logsInfo: [String: Any] = [:]
    for (name, url) in logSources {
        let size = FileFetcher.size(of: url)
        let lines = tailLines(of: url, maxLines: 25)
        logsInfo[name] = [
            "path": url.path,
            "exists": fm.fileExists(atPath: url.path),
            "bytes": size,
            "tail": lines,
        ]
    }

    // 6. Structured health checks (`[{id, label, status, detail, fix, action}]`)
    var checks: [[String: Any]] = []
    func addCheck(id: String, label: String, status: String, detail: String, fix: String, action: String? = nil) {
        var entry: [String: Any] = [
            "id": id,
            "label": label,
            "status": status,
            "detail": detail,
            "fix": fix,
        ]
        if let action { entry["action"] = action }
        checks.append(entry)
    }

    let needOpenVINOModels = activeDevice == "npu" || activeDevice == "intel-gpu"
        || (detectedNPU != nil && probe?.npuAvailable == true)
        || (detectedIntelGPU != nil && probe?.gpuAvailable == true)
    let modelsOK = (ggufModelsResult.complete || ((activeDevice == "npu" || activeDevice == "intel-gpu") && npuModelsResult.complete))
        && (!needOpenVINOModels || npuModelsResult.complete)
    if modelsOK {
        addCheck(id: "models", label: "AI Models", status: "ok",
                 detail: "All required model files are present and verified.", fix: "")
    } else {
        var missingCount = ggufModelsResult.missing.count
        if needOpenVINOModels { missingCount += npuModelsResult.missing.count }
        addCheck(id: "models", label: "AI Models", status: "warn",
                 detail: "\(missingCount) required model \(missingCount == 1 ? "file is" : "files are") missing.",
                 fix: "Run: digup download-model", action: "retry_model")
    }

    if let npuAccessError {
        addCheck(id: "npu", label: "Intel NPU", status: "warn",
                 detail: npuAccessError,
                 fix: "Add your user to the 'render' group and sign back in.", action: "open_logs")
    } else if detectedNPU != nil || activeDevice == "npu" {
        if let probe, !probe.npuAvailable {
            addCheck(id: "npu", label: "Intel NPU", status: "warn",
                     detail: probe.error ?? "Intel NPU probe failed.",
                     fix: "Verify Intel NPU drivers and OpenVINO worker setup.", action: "open_logs")
        } else if scriptSyncNeeded {
            addCheck(id: "npu", label: "Intel NPU", status: "warn",
                     detail: "Bundled digup_npu_worker.py is newer than the installed copy.",
                     fix: "Run digup download-model --openvino or restart the OpenVINO worker to auto-sync.")
        } else {
            let labelName = probe?.npuName ?? detectedNPU?.name ?? "Intel NPU"
            addCheck(id: "npu", label: "Intel NPU", status: "ok",
                     detail: "\(labelName) ready.", fix: "")
        }
    }

    if let gpuAccessError {
        addCheck(id: "intel_gpu", label: "Intel GPU", status: "warn",
                 detail: gpuAccessError,
                 fix: "Add your user to the 'render' group and sign back in.", action: "open_logs")
    } else if detectedIntelGPU != nil || activeDevice == "intel-gpu" {
        if let probe, !probe.gpuAvailable {
            addCheck(id: "intel_gpu", label: "Intel GPU", status: "warn",
                     detail: probe.gpuError ?? probe.error ?? "Intel GPU OpenVINO probe failed.",
                     fix: "Verify Intel GPU drivers (Level Zero / OpenCL) and OpenVINO worker setup.", action: "open_logs")
        } else if scriptSyncNeeded {
            addCheck(id: "intel_gpu", label: "Intel GPU", status: "warn",
                     detail: "Bundled digup_npu_worker.py is newer than the installed copy.",
                     fix: "Run digup download-model --openvino or restart the OpenVINO worker to auto-sync.")
        } else {
            let labelName = probe?.gpuName ?? detectedIntelGPU?.name ?? "Intel GPU"
            addCheck(id: "intel_gpu", label: "Intel GPU", status: "ok",
                     detail: "\(labelName) ready (OpenVINO).", fix: "")
        }
    }

    #if canImport(AVFoundation)
    addCheck(id: "tools", label: "Media Tools", status: "ok",
             detail: "AVFoundation and ImageIO are available.", fix: "")
    #else
    let hasFFmpeg = MediaExtractorControl.ffmpegPath != nil
    let hasFFprobe = MediaExtractorControl.ffprobePath != nil
    if hasFFmpeg && hasFFprobe {
        addCheck(id: "tools", label: "Media Tools", status: "ok",
                 detail: "ffmpeg and ffprobe are available.", fix: "")
    } else {
        let missing = [hasFFmpeg ? nil : "ffmpeg", hasFFprobe ? nil : "ffprobe"].compactMap { $0 }.joined(separator: ", ")
        addCheck(id: "tools", label: "Media Tools", status: "warn",
                 detail: "Missing \(missing); audio and video extraction will be skipped.",
                 fix: "Install ffmpeg or bundle Vendor/ffmpeg.")
    }
    #endif

    let totalFailed = mainInspected.failed + codeInspected.failed
    if let err = mainInspected.error ?? codeInspected.error {
        addCheck(id: "index", label: "Index Integrity", status: "error",
                 detail: err, fix: "Run: digup check --deep", action: "open_logs")
    } else if totalFailed > 0 {
        addCheck(id: "index", label: "Index Integrity", status: "warn",
                 detail: "\(totalFailed) \(totalFailed == 1 ? "file" : "files") couldn't be read.",
                 fix: "Run: digup retry-failed", action: "retry_failed")
    } else if mainInspected.exists || codeInspected.exists {
        let totalSearchable = mainInspected.searchable + codeInspected.searchable
        let totalFiles = mainInspected.files + codeInspected.files
        let totalVectors = mainInspected.vectors + codeInspected.vectors
        addCheck(id: "index", label: "Index Integrity", status: "ok",
                 detail: "\(totalSearchable)/\(totalFiles) files searchable (\(totalVectors) vectors).", fix: "")
    } else {
        addCheck(id: "index", label: "Index Integrity", status: "ok",
                 detail: "No index database created yet.", fix: "")
    }

    if costs.speed?.doubtful == true {
        addCheck(id: "benchmark", label: "Hardware Benchmark", status: "warn",
                 detail: "Saved benchmark looked inconsistent (machine was busy).",
                 fix: "Run: digup speed --model", action: "rerun_speed")
    } else if costs.speed?.benchmark == nil && costs.speed?.kinds == nil {
        addCheck(id: "benchmark", label: "Hardware Benchmark", status: "warn",
                 detail: "No hardware speed benchmark recorded yet.",
                 fix: "Run: digup speed --model", action: "rerun_speed")
    } else {
        addCheck(id: "benchmark", label: "Hardware Benchmark", status: "ok",
                 detail: "Active device: \(activeDevice).", fix: "")
    }

    if let free = diskFreeBytes {
        if free < 1_000_000_000 {
            addCheck(id: "disk", label: "Disk Space", status: "error",
                     detail: "Only \(formatByteCount(free)) free on the index volume.",
                     fix: "Free up disk space or run: digup compact")
        } else if free < 5_000_000_000 {
            addCheck(id: "disk", label: "Disk Space", status: "warn",
                     detail: "\(formatByteCount(free)) free on the index volume.",
                     fix: "Consider freeing disk space or running: digup compact")
        } else {
            addCheck(id: "disk", label: "Disk Space", status: "ok",
                     detail: "\(formatByteCount(free)) free on the index volume.", fix: "")
        }
    }

    var npuDict: [String: Any] = [
        "detected": detectedNPU != nil,
        "name": detectedNPU?.name ?? "",
        "generation": detectedNPU?.generation.rawValue ?? "",
        "pci_id": detectedNPU?.pciDeviceID ?? "",
        "access_error": npuAccessError ?? "",
        "script_sync_needed": scriptSyncNeeded,
        "worker_dir": workerDir?.path ?? "",
        "python": workerPython?.path ?? "",
        "runtime_stamp": installedStamp ?? "",
        "expected_stamp": IntelNPUBootstrap.runtimeStamp,
        "cache_dir": IntelNPU.cacheDirectory(in: indexFolder).path,
        "cached_stages": npuCache.stages,
        "missing_stages": missingStages,
        "expected_stages_count": IntelNPU.expectedCacheStages.count,
        "cache_bytes": npuCache.bytes,
    ]
    if let probe {
        npuDict["probe"] = [
            "available": probe.npuAvailable,
            "devices": probe.devices,
            "npu_name": probe.npuName ?? "",
            "npu_arch": probe.npuArch ?? "",
            "openvino_version": probe.openvinoVersion ?? "",
            "error": probe.npuAvailable ? "" : (probe.error ?? ""),
        ]
    }

    var intelGPUDict: [String: Any] = [
        "detected": detectedIntelGPU != nil,
        "name": detectedIntelGPU?.name ?? "",
        "pci_id": detectedIntelGPU?.pciID ?? "",
        "is_discrete": detectedIntelGPU?.isDiscrete ?? false,
        "access_error": gpuAccessError ?? "",
        "cache_dir": IntelNPU.cacheDirectory(in: indexFolder).path,
        "cached_stages": intelGPUCache.stages,
        "missing_stages": missingIntelGPUStages,
        "expected_stages_count": IntelNPU.expectedCacheStages.count,
        "cache_bytes": intelGPUCache.bytes,
    ]
    if let probe {
        var gpuProbe: [String: Any] = [
            "available": probe.gpuAvailable,
            "device": probe.gpuDevice ?? "",
            "gpu_device": probe.gpuDevice ?? "",
            "gpu_name": probe.gpuName ?? "",
            "gpu_arch": probe.gpuArch ?? "",
            "gpu_type": probe.gpuType ?? "",
            "openvino_version": probe.openvinoVersion ?? "",
            "error": probe.gpuAvailable ? "" : (probe.gpuError ?? probe.error ?? ""),
        ]
        if let mem = probe.gpuTotalMemBytes {
            gpuProbe["gpu_total_mem_bytes"] = mem
        }
        intelGPUDict["probe"] = gpuProbe
    }

    var report: [String: Any] = [
        "event": "doctor",
        "platform": platformLabel(),
        "memory_bytes": Int64(ProcessInfo.processInfo.physicalMemory),
        "active_device": activeDevice,
        "forced_device": forcedDevice ?? "",
        "llama_runtime": LlamaEmbedder.buildTag,
        "llama_has_gpu": reportedHasGPU,
        "vulkan_gpus": vulkanGPUs,
        "skipped_intel_vulkan_gpus": skippedIntelVulkanGPUs,
        "npu_runtime": IntelNPU.modelInfo.runtime,
        "tools": [
            "ffmpeg": MediaExtractorControl.ffmpegPath ?? "",
            "ffprobe": MediaExtractorControl.ffprobePath ?? "",
        ],
        "npu": npuDict,
        "intel_gpu": intelGPUDict,
        "models": [
            "folder": modelsFolder.path,
            "gguf": ggufModels,
            "intel_npu": npuModels,
        ],
        "index": indexInfo,
        "code_index": codeIndexInfo,
        "checks": checks,
        "performance": perfInfo,
        "logs_folder": logsFolder.path,
        "logs": logsInfo,
    ]
    if let diskFreeBytes {
        report["disk_free_bytes"] = diskFreeBytes
    }

    if jsonMode {
        ProtocolOutput.writeJSON(report)
        return
    }

    // Human-readable one-shot summary
    let gpuLabel = llamaHasGPU.map(String.init) ?? "skipped (--fast)"
    print("=== DigUp Doctor ===")
    print("platform:      \(platformLabel()) · \(formatByteCount(Int64(ProcessInfo.processInfo.physicalMemory))) RAM"
          + (diskFreeBytes.map { " · \(formatByteCount($0)) disk free" } ?? ""))
    print("device:        \(activeDevice)\(forcedDevice.map { " (forced via DIGUP_DEVICE=\($0))" } ?? "")")
    print("runtimes:      llama.cpp \(LlamaEmbedder.buildTag) (gpu=\(gpuLabel)) · \(IntelNPU.modelInfo.runtime)")
    if !vulkanGPUs.isEmpty {
        let names = vulkanGPUs.compactMap { $0["name"] as? String }.joined(separator: ", ")
        print("vulkan gpus:   \(names)")
    }
    if !skippedIntelVulkanGPUs.isEmpty {
        print("vulkan skip:   \(skippedIntelVulkanGPUs.joined(separator: ", ")) (routed to OpenVINO)")
    }
    #if canImport(AVFoundation)
    print("tools:         AVFoundation and ImageIO (built-in)")
    #else
    print("tools:         ffmpeg=\(MediaExtractorControl.ffmpegPath ?? "missing") · ffprobe=\(MediaExtractorControl.ffprobePath ?? "missing")")
    #endif
    if let detectedNPU {
        print("intel npu:     \(detectedNPU.name) (\(detectedNPU.generation.rawValue))"
              + (scriptSyncNeeded ? " · worker script update available" : ""))
    } else if let npuAccessError {
        print("intel npu:     permission error (\(npuAccessError))")
    } else {
        print("intel npu:     not detected")
    }
    if let detectedIntelGPU {
        let gpuKind = detectedIntelGPU.isDiscrete ? "discrete" : "integrated"
        print("intel gpu:     \(detectedIntelGPU.name) (\(gpuKind))"
              + (scriptSyncNeeded ? " · worker script update available" : ""))
    } else if let gpuAccessError {
        print("intel gpu:     permission error (\(gpuAccessError))")
    } else {
        print("intel gpu:     not detected")
    }
    if let probe {
        if detectedNPU != nil || activeDevice == "npu" || probe.npuAvailable {
            let probeLine = probe.npuAvailable
                ? "ready (\(probe.npuName ?? "NPU"), arch \(probe.npuArch ?? "?"), OpenVINO \(probe.openvinoVersion ?? "?"))"
                : "unavailable (\(probe.error ?? "unknown error"))"
            print("npu probe:     \(probeLine)")
            print("npu cache:     \(npuCache.stages.count)/\(IntelNPU.expectedCacheStages.count) stages cached (\(formatByteCount(npuCache.bytes)))"
                + (missingStages.isEmpty ? "" : " · missing: \(missingStages.joined(separator: ", "))"))
        }
        if detectedIntelGPU != nil || activeDevice == "intel-gpu" || probe.gpuAvailable {
            let gpuProbeLine = probe.gpuAvailable
                ? "ready (\(probe.gpuName ?? probe.gpuDevice ?? "GPU"), OpenVINO \(probe.openvinoVersion ?? "?"))"
                : "unavailable (\(probe.gpuError ?? probe.error ?? "unknown error"))"
            print("igpu probe:    \(gpuProbeLine)")
            print("igpu cache:    \(intelGPUCache.stages.count)/\(IntelNPU.expectedCacheStages.count) stages cached (\(formatByteCount(intelGPUCache.bytes)))"
                + (missingIntelGPUStages.isEmpty ? "" : " · missing: \(missingIntelGPUStages.joined(separator: ", "))"))
        }
    }
    print("models:        \(tilde(modelsFolder.path))")
    print("  gguf:        \(ggufModels["present"] ?? 0)/\(ggufModels["total"] ?? 0) (\(formatByteCount(ggufModels["bytes"] as? Int64 ?? 0)))")
    print("  openvino:    \(npuModels["present"] ?? 0)/\(npuModels["total"] ?? 0) (\(formatByteCount(npuModels["bytes"] as? Int64 ?? 0)))")

    func printIndexSummary(_ title: String, _ info: [String: Any]) {
        print("\(title)\(tilde(info["file"] as? String ?? indexFolder.path))")
        if let err = info["error"] as? String {
            print("  error:       \(err)")
        } else if (info["exists"] as? Bool) == true {
            print("  stats:       \(info["searchable"] ?? 0)/\(info["files"] ?? 0) searchable · \(info["pending"] ?? 0) pending · \(info["failed"] ?? 0) failed · \(info["vectors"] ?? 0) vectors (\(formatByteCount(info["bytes"] as? Int64 ?? 0)))")
            if let failedList = info["failed_files"] as? [[String: Any]], !failedList.isEmpty {
                print("  failed files:")
                for item in failedList.prefix(5) {
                    print("    - [\(item["kind"] ?? "?")] \(item["name"] ?? "?"): \(item["detail"] ?? "no detail")")
                }
            }
        } else {
            print("  stats:       no index database yet")
        }
    }
    printIndexSummary("index:         ", indexInfo)
    if (codeIndexInfo["exists"] as? Bool) == true {
        printIndexSummary("code index:    ", codeIndexInfo)
    }

    print("checks:")
    for check in checks {
        let status = (check["status"] as? String ?? "ok").uppercased().padding(toLength: 5, withPad: " ", startingAt: 0)
        let label = check["label"] as? String ?? ""
        let detail = check["detail"] as? String ?? ""
        let fix = check["fix"] as? String ?? ""
        print("  [\(status)] \(label): \(detail)\(fix.isEmpty ? "" : " → \(fix)")")
    }

    if let bench = costs.speed?.benchmark {
        print("benchmark:")
        if let n = bench.npu {
            print(String(format: "  npu:         text %.0f ms · pic %.0f ms · frame %.0f ms · audio %.0f ms · load %.2f s%@",
                         n.text * 1000, n.picture * 1000, n.frame * 1000, n.sound * 1000, n.load,
                         bench.npuAgreement.map { String(format: " · cos %.4f", $0) } ?? ""))
        }
        if let ig = bench.intelGpu {
            print(String(format: "  intel-gpu:   text %.0f ms · pic %.0f ms · frame %.0f ms · audio %.0f ms · load %.2f s%@",
                         ig.text * 1000, ig.picture * 1000, ig.frame * 1000, ig.sound * 1000, ig.load,
                         bench.intelGpuAgreement.map { String(format: " · cos %.4f", $0) } ?? ""))
        }
        if let g = bench.gpu {
            print(String(format: "  gpu:         text %.0f ms · pic %.0f ms · frame %.0f ms · audio %.0f ms · load %.2f s%@",
                         g.text * 1000, g.picture * 1000, g.frame * 1000, g.sound * 1000, g.load,
                         bench.gpuAgreement.map { String(format: " · cos %.4f", $0) } ?? ""))
        }
        if let c = bench.cpu {
            print(String(format: "  cpu:         text %.0f ms · pic %.0f ms · frame %.0f ms · audio %.0f ms · load %.2f s",
                         c.text * 1000, c.picture * 1000, c.frame * 1000, c.sound * 1000, c.load))
        }
    }
    if !costs.tallies.isEmpty {
        print("measured indexing:")
        for (name, tally) in costs.tallies.sorted(by: { $0.key < $1.key })
            where tally.units > 0 && tally.units.isFinite && tally.seconds.isFinite {
            let label = name.padding(toLength: 12, withPad: " ", startingAt: 0)
            print(String(format: "  %@ %4.0f ms/unit (%.0f units)", label,
                         tally.seconds / tally.units * 1000, tally.units))
        }
    }
    for (name, _) in logSources {
        if let entry = logsInfo[name] as? [String: Any], let tail = entry["tail"] as? [String], !tail.isEmpty {
            print("log \(name) (last \(min(tail.count, 5)) lines):")
            for line in tail.suffix(5) {
                print("  \(line)")
            }
        }
    }
}

private func freeDiskBytes(at url: URL) -> Int64? {
    let fm = FileManager.default
    var probe = url
    while !fm.fileExists(atPath: probe.path) {
        let parent = probe.deletingLastPathComponent()
        if parent.path == probe.path { break }
        probe = parent
    }
    #if os(macOS)
    if let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
        if let important = values.volumeAvailableCapacityForImportantUsage { return important }
        if let avail = values.volumeAvailableCapacity { return Int64(avail) }
    }
    #elseif os(Linux)
    var st = statvfs()
    if statvfs(probe.path, &st) == 0 {
        let blockSize = UInt64(st.f_frsize > 0 ? st.f_frsize : st.f_bsize)
        let bytes = UInt64(st.f_bavail).multipliedReportingOverflow(by: blockSize)
        if !bytes.overflow && bytes.partialValue <= UInt64(Int64.max) {
            return Int64(bytes.partialValue)
        }
    }
    #elseif os(Windows)
    var native = probe.path.replacingOccurrences(of: "/", with: "\\")
    if native.count >= 3, native.first == "\\",
       native[native.index(native.startIndex, offsetBy: 2)] == ":" {
        native.removeFirst()
    }
    var freeAvail = ULARGE_INTEGER()
    let ok = native.withCString(encodedAs: UTF16.self) { path in
        GetDiskFreeSpaceExW(path, &freeAvail, nil, nil)
    }
    if ok && freeAvail.QuadPart <= UInt64(Int64.max) {
        return Int64(freeAvail.QuadPart)
    }
    #endif
    if let attrs = try? fm.attributesOfFileSystem(forPath: probe.path),
       let num = attrs[.systemFreeSize] as? NSNumber {
        return num.int64Value
    }
    return nil
}

private func defaultLogsFolder(indexFolder: URL, environment: [String: String]) -> URL {
    #if os(Windows)
    let local = IntelNPUBootstrap.envValue("LOCALAPPDATA", in: environment)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("AppData/Local")
    return local.appendingPathComponent("com.abdurrahim.DigUp/logs")
    #elseif os(Linux)
    let data = IntelNPUBootstrap.envValue("XDG_DATA_HOME", in: environment)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share")
    return data.appendingPathComponent("com.abdurrahim.DigUp/logs")
    #else
    return indexFolder
    #endif
}

private func platformLabel() -> String {
    #if os(Windows)
    let os = "windows"
    #elseif os(Linux)
    let os = "linux"
    #elseif os(macOS)
    let os = "macos"
    #else
    let os = "unknown"
    #endif
    #if arch(x86_64)
    let arch = "x64"
    #elseif arch(arm64)
    let arch = "arm64"
    #else
    let arch = "unknown"
    #endif
    return "\(os)-\(arch)"
}

/// Reads at most a bounded 32 KiB tail from `url`, dropping any truncated leading partial line when seeking past offset 0.
private func tailLines(of url: URL, maxLines: Int) -> [String] {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
    defer { try? handle.close() }
    let size = (try? handle.seekToEnd()) ?? 0
    guard size > 0 else { return [] }
    let window = 32 * 1024
    let sought = size > UInt64(window)
    if sought {
        try? handle.seek(toOffset: size - UInt64(window))
    } else {
        try? handle.seek(toOffset: 0)
    }
    var data = (try? handle.read(upToCount: window)) ?? Data()
    if sought, let firstNewline = data.firstIndex(of: 0x0A) {
        let nextIndex = data.index(after: firstNewline)
        if nextIndex < data.endIndex {
            data = data[nextIndex...]
        } else {
            return []
        }
    }
    let text = String(decoding: data, as: UTF8.self)
    return text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        .map(String.init)
        .filter { !$0.isEmpty }
        .suffix(maxLines)
}

private func formatByteCount(_ bytes: Int64) -> String {
    let v = Double(bytes)
    if v >= 1_000_000_000 { return String(format: "%.2f GB", v / 1_000_000_000) }
    if v >= 1_000_000 { return String(format: "%.1f MB", v / 1_000_000) }
    if v >= 1_000 { return String(format: "%.0f KB", v / 1_000) }
    return "\(bytes) B"
}
