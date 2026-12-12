import DigUpKit
import Foundation
import LlamaRuntime

/// `digup doctor [--json] [--fast] [--index DIR] [--models DIR] [--logs DIR]`: one-shot diagnostic and performance
/// snapshot covering hardware/NPU probe, models, OpenVINO NPU blob cache, ffmpeg, index & failed files, saved
/// benchmarks, measured real-world indexing costs, and recent log tails.
func doctor(_ args: Arguments) throws {
    let env = ProcessInfo.processInfo.environment
    let indexFolder = args.indexFolder
    let modelsFolder = args.values["--models"].map(Arguments.folderURL)
        ?? env["DIGUP_MODELS"].flatMap { $0.isEmpty ? nil : Arguments.folderURL($0) }
        ?? ModelFiles.installed
    let logsFolder = args.values["--logs"].map(Arguments.folderURL) ?? defaultLogsFolder(indexFolder: indexFolder)
    let jsonMode = args.flags.contains("--json")
    let fastMode = args.flags.contains("--fast")
    let fm = FileManager.default

    let costs = MeasuredCosts.load(from: indexFolder)
    let forcedDevice: String? = env["DIGUP_DEVICE"].flatMap {
        let value = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value.isEmpty ? nil : value
    }
    let llamaHasGPU: Bool? = fastMode ? nil : LlamaEmbedder.hasGPU
    let reportedHasGPU = llamaHasGPU ?? (costs.speed?.benchmark?.gpu != nil || costs.speed?.device == "gpu")
    let activeDevice = forcedDevice ?? costs.speed?.device
        ?? (useIntelNPU ? "npu" : ((!LlamaEmbedder.cpuOnly && reportedHasGPU) ? "gpu" : "cpu"))

    // 1. Intel NPU hardware + OpenVINO probe + worker bootstrap status
    let detectedNPU = IntelNPU.detect(environment: env)
    let workerDir = IntelNPU.workerDirectory(environment: env)
    let workerPython = workerDir.flatMap { IntelNPU.pythonExecutable(in: $0, environment: env) }
    let stampFile = IntelNPU.installedWorkerDirectory.appendingPathComponent(".ready")
    let installedStamp = (try? String(contentsOf: stampFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    let probe: IntelNPU.ProbeResult? = (!fastMode && detectedNPU != nil && workerPython != nil)
        ? IntelNPU.probe(workerDir: workerDir, environment: env)
        : nil

    // 2. Models & OpenVINO NPU blob cache
    func modelGroup(_ files: [ModelFiles.File]) -> [String: Any] {
        var present = 0
        var missingNames: [String] = []
        var partialNames: [String] = []
        var bytesOnDisk: Int64 = 0
        let expectedBytes = files.reduce(Int64(0)) { $0 + $1.bytes }
        for file in files {
            let final = modelsFolder.appendingPathComponent(file.name)
            let size = FileFetcher.size(of: final)
            if size == file.bytes {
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
        return [
            "present": present,
            "total": files.count,
            "complete": missingNames.isEmpty,
            "bytes": bytesOnDisk,
            "expected_bytes": expectedBytes,
            "missing": missingNames,
            "partial": partialNames,
        ]
    }
    let ggufModels = modelGroup(ModelFiles.all)
    let npuModels = modelGroup(ModelFiles.IntelNPU.all)
    let npuCache = IntelNPU.cachedStages(in: indexFolder)
    let missingStages = IntelNPU.expectedCacheStages.filter { !npuCache.stages.contains($0) }

    // 3. Index health & failed files
    var indexInfo: [String: Any] = [
        "folder": indexFolder.path,
        "exists": false,
    ]
    let mainDB = indexFolder.appendingPathComponent(IndexStore.mainFile)
    if fm.fileExists(atPath: mainDB.path) {
        let dbBytes = ["", "-wal", "-shm"].reduce(Int64(0)) { sum, suffix in
            sum + FileFetcher.size(of: URL(fileURLWithPath: mainDB.path + suffix))
        }
        do {
            let store = try IndexStore(directory: indexFolder)
            let counts = try? store.counts()
            let failed = (try? store.failedFiles(limit: 15)) ?? []
            var totalFiles = 0, searchable = 0, pending = 0, failedCount = 0, skipped = 0
            var byKind: [String: [String: Int]] = [:]
            if let counts {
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
            }
            indexInfo = [
                "folder": indexFolder.path,
                "exists": true,
                "bytes": dbBytes,
                "files": totalFiles,
                "searchable": searchable,
                "pending": pending,
                "failed": failedCount,
                "skipped": skipped,
                "vectors": counts?.vectors ?? 0,
                "segments": counts?.segments ?? 0,
                "unfinished_files": counts?.unfinished ?? 0,
                "unfinished_units": counts?.left ?? 0,
                "vector_source": (try? store.meta("vector_source")) ?? "",
                "by_kind": byKind,
                "failed_files": failed.map { item -> [String: Any] in
                    [
                        "path": item.path,
                        "name": URL(fileURLWithPath: item.path).lastPathComponent,
                        "kind": item.kind.rawValue,
                        "detail": item.detail ?? "",
                    ]
                },
            ]
        } catch {
            indexInfo = [
                "folder": indexFolder.path,
                "exists": true,
                "bytes": dbBytes,
                "error": "\(error)",
            ]
        }
    }
    let stoppedURL = StoppedFile.location(in: indexFolder)
    if let data = try? Data(contentsOf: stoppedURL),
       let stopped = try? JSONDecoder().decode(StoppedFile.self, from: data) {
        indexInfo["stopped_file"] = ["path": stopped.path ?? "", "why": stopped.why]
    }

    // 4. Performance: saved benchmark + real-world tallies
    var perfInfo: [String: Any] = [
        "device": costs.speed?.device ?? activeDevice,
        "checks": costs.speed?.checks ?? 0,
        "doubtful": costs.speed?.doubtful ?? false,
        "npu_checked": costs.speed?.npuChecked ?? false,
        "npu_runtime": costs.speed?.npuRuntime ?? "",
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
        if bench.gpu != nil { bDict["gpu"] = deviceDict(bench.gpu) }
        if bench.cpu != nil { bDict["cpu"] = deviceDict(bench.cpu) }
        if let a = bench.npuAgreement, a.isFinite { bDict["npu_agreement"] = a }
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

    // 5. Log tails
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

    var npuDict: [String: Any] = [
        "detected": detectedNPU != nil,
        "name": detectedNPU?.name ?? "",
        "generation": detectedNPU?.generation.rawValue ?? "",
        "pci_id": detectedNPU?.pciDeviceID ?? "",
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
            "available": probe.available,
            "devices": probe.devices,
            "npu_name": probe.npuName ?? "",
            "npu_arch": probe.npuArch ?? "",
            "openvino_version": probe.openvinoVersion ?? "",
            "error": probe.error ?? "",
        ]
    }

    let report: [String: Any] = [
        "event": "doctor",
        "platform": platformLabel(),
        "memory_bytes": Int64(ProcessInfo.processInfo.physicalMemory),
        "active_device": activeDevice,
        "forced_device": forcedDevice ?? "",
        "llama_runtime": LlamaEmbedder.buildTag,
        "llama_has_gpu": reportedHasGPU,
        "npu_runtime": IntelNPU.modelInfo.runtime,
        "tools": [
            "ffmpeg": MediaExtractorControl.ffmpegPath ?? "",
            "ffprobe": MediaExtractorControl.ffprobePath ?? "",
        ],
        "npu": npuDict,
        "models": [
            "folder": modelsFolder.path,
            "gguf": ggufModels,
            "intel_npu": npuModels,
        ],
        "index": indexInfo,
        "performance": perfInfo,
        "logs_folder": logsFolder.path,
        "logs": logsInfo,
    ]

    if jsonMode {
        emit(report)
        return
    }

    // Human-readable one-shot summary
    let gpuLabel = llamaHasGPU.map(String.init) ?? "skipped (--fast)"
    print("=== DigUp Doctor ===")
    print("platform:      \(platformLabel()) · \(formatByteCount(Int64(ProcessInfo.processInfo.physicalMemory))) RAM")
    print("device:        \(activeDevice)\(forcedDevice.map { " (forced via DIGUP_DEVICE=\($0))" } ?? "")")
    print("runtimes:      llama.cpp \(LlamaEmbedder.buildTag) (gpu=\(gpuLabel)) · \(IntelNPU.modelInfo.runtime)")
    print("tools:         ffmpeg=\(MediaExtractorControl.ffmpegPath ?? "missing") · ffprobe=\(MediaExtractorControl.ffprobePath ?? "missing")")
    if let detectedNPU {
        print("intel npu:     \(detectedNPU.name) (\(detectedNPU.generation.rawValue))")
    } else {
        print("intel npu:     not detected")
    }
    if let probe {
        let probeLine = probe.available
            ? "ready (\(probe.npuName ?? "NPU"), arch \(probe.npuArch ?? "?"), OpenVINO \(probe.openvinoVersion ?? "?"))"
            : "unavailable (\(probe.error ?? "unknown error"))"
        print("npu probe:     \(probeLine)")
        print("npu cache:     \(npuCache.stages.count)/\(IntelNPU.expectedCacheStages.count) stages cached (\(formatByteCount(npuCache.bytes)))"
            + (missingStages.isEmpty ? "" : " · missing: \(missingStages.joined(separator: ", "))"))
    }
    print("models:        \(tilde(modelsFolder.path))")
    print("  gguf:        \(ggufModels["present"] ?? 0)/\(ggufModels["total"] ?? 0) (\(formatByteCount(ggufModels["bytes"] as? Int64 ?? 0)))")
    print("  intel-npu:   \(npuModels["present"] ?? 0)/\(npuModels["total"] ?? 0) (\(formatByteCount(npuModels["bytes"] as? Int64 ?? 0)))")

    print("index:         \(tilde(indexFolder.path))")
    if let err = indexInfo["error"] as? String {
        print("  error:       \(err)")
    } else if (indexInfo["exists"] as? Bool) == true {
        print("  stats:       \(indexInfo["searchable"] ?? 0)/\(indexInfo["files"] ?? 0) searchable · \(indexInfo["pending"] ?? 0) pending · \(indexInfo["failed"] ?? 0) failed · \(indexInfo["vectors"] ?? 0) vectors (\(formatByteCount(indexInfo["bytes"] as? Int64 ?? 0)))")
        if let failedList = indexInfo["failed_files"] as? [[String: Any]], !failedList.isEmpty {
            print("  failed files:")
            for item in failedList.prefix(5) {
                print("    - [\(item["kind"] ?? "?")] \(item["name"] ?? "?"): \(item["detail"] ?? "no detail")")
            }
        }
    } else {
        print("  stats:       no index database yet")
    }

    if let bench = costs.speed?.benchmark {
        print("benchmark:")
        if let n = bench.npu {
            print(String(format: "  npu:         text %.0f ms · pic %.0f ms · frame %.0f ms · audio %.0f ms · load %.2f s%@",
                         n.text * 1000, n.picture * 1000, n.frame * 1000, n.sound * 1000, n.load,
                         bench.npuAgreement.map { String(format: " · cos %.4f", $0) } ?? ""))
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

private func defaultLogsFolder(indexFolder: URL) -> URL {
    #if os(Windows)
    let local = ProcessInfo.processInfo.environment["LOCALAPPDATA"]
        .map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("AppData/Local")
    return local.appendingPathComponent("com.abdurrahim.DigUp/logs")
    #elseif os(Linux)
    let data = ProcessInfo.processInfo.environment["XDG_DATA_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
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

private func tailLines(of url: URL, maxLines: Int) -> [String] {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
    defer { try? handle.close() }
    let size = (try? handle.seekToEnd()) ?? 0
    guard size > 0 else { return [] }
    let window: UInt64 = 32 * 1024
    if size > window { try? handle.seek(toOffset: size - window) } else { try? handle.seek(toOffset: 0) }
    let data = (try? handle.readToEnd()) ?? Data()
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
