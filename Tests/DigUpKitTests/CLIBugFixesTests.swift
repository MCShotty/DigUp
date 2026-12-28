import Foundation
import Testing
@testable import DigUpKit
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// End-to-end CLI regression tests covering OpenVINO/Vulkan device routing, `doctor`, `download-model`,
/// `search` flag & inline operator parsing, `ProtocolOutput` isolation + `FD_CLOEXEC`, `search-service` idle exit,
/// and `index-service` `SharedEmbedder` recovery on `WorkerError`.
@Suite(.serialized)
final class CLIBugFixesTests {
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DigUpCLITests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    private struct CLIResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let elapsed: TimeInterval
    }

    private static let picturesDir: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Pictures")

    private static let packageRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static func findDigUpExecutable() -> URL? {
        let fm = FileManager.default
        #if os(Windows)
        let exeName = "digup.exe"
        #else
        let exeName = "digup"
        #endif

        var candidates: [URL] = []

        // 1. Sibling of the test binary / bundle (works for both SwiftPM and SwiftBuild layouts).
        var cursor = Bundle(for: CLIBugFixesTests.self).bundleURL.deletingLastPathComponent()
        for _ in 0..<4 {
            candidates.append(cursor.appendingPathComponent(exeName))
            cursor = cursor.deletingLastPathComponent()
        }
        if let arg0 = ProcessInfo.processInfo.arguments.first, !arg0.isEmpty {
            var argCursor = URL(fileURLWithPath: arg0).deletingLastPathComponent()
            for _ in 0..<4 {
                candidates.append(argCursor.appendingPathComponent(exeName))
                argCursor = argCursor.deletingLastPathComponent()
            }
        }

        // 2. Standard SwiftPM / SwiftBuild product locations under the repo root.
        let buildDir = packageRoot.appendingPathComponent(".build")
        candidates.append(buildDir.appendingPathComponent("debug").appendingPathComponent(exeName))
        candidates.append(buildDir.appendingPathComponent("release").appendingPathComponent(exeName))
        let productsDir = buildDir.appendingPathComponent("out/Products")
        if let entries = try? fm.contentsOfDirectory(atPath: productsDir.path) {
            for entry in entries.sorted() {
                candidates.append(productsDir.appendingPathComponent(entry).appendingPathComponent(exeName))
            }
        }
        if let entries = try? fm.contentsOfDirectory(atPath: buildDir.path) {
            for entry in entries.sorted() {
                for config in ["debug", "release"] {
                    candidates.append(buildDir.appendingPathComponent(entry).appendingPathComponent(config).appendingPathComponent(exeName))
                }
            }
        }

        // Deduplicate resolved paths and pick the most recently modified executable so cached stale builds
        // never shadow a freshly compiled debug or release binary (e.g. CI `swift build -c release && swift test`).
        var seen = Set<String>()
        let valid = candidates.compactMap { url -> (url: URL, mtime: Date)? in
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            guard seen.insert(resolved.path).inserted,
                  IntelNPU.isExecutableRegularFile(atPath: resolved.path) else {
                return nil
            }
            let mtime = (try? fm.attributesOfItem(atPath: resolved.path)[.modificationDate] as? Date) ?? .distantPast
            return (resolved, mtime)
        }
        return valid.max(by: { $0.mtime < $1.mtime })?.url
    }

    private static func findPython3() -> URL? {
        #if os(Windows)
        let names = ["python.exe", "python3.exe"]
        #else
        let names = ["python3", "python"]
        #endif
        let env = ProcessInfo.processInfo.environment
        for name in names {
            if let found = IntelNPUBootstrap.findOnPath(name, environment: env),
               IntelNPU.isExecutableRegularFile(atPath: found.path) {
                return found
            }
        }
        #if !os(Windows)
        for fallback in ["/usr/bin/python3", "/usr/local/bin/python3", "/opt/homebrew/bin/python3"] {
            if IntelNPU.isExecutableRegularFile(atPath: fallback) {
                return URL(fileURLWithPath: fallback)
            }
        }
        #endif
        return nil
    }

    private func runCLI(
        _ args: [String],
        env extraEnv: [String: String?] = [:],
        stdin: String? = nil,
        timeout: TimeInterval = 20
    ) throws -> CLIResult {
        let exe = try #require(Self.findDigUpExecutable(), "digup executable must be built before running CLI tests")
        let process = Process()
        process.executableURL = exe
        process.arguments = args
        process.currentDirectoryURL = folder

        var env = ProcessInfo.processInfo.environment
        // Clear DigUp routing variables by default so host environment does not leak into tests.
        let resetKeys = ["DIGUP_DEVICE", "DIGUP_INTEL_NPU", "DIGUP_INTEL_GPU",
                         "DIGUP_NPU_WORKER_DIR", "DIGUP_NPU_PYTHON", "DIGUP_WORKER_DIR", "DIGUP_MODELS"]
        for key in resetKeys {
            env = env.filter { $0.key.caseInsensitiveCompare(key) != .orderedSame }
        }
        for (k, v) in extraEnv {
            env = env.filter { $0.key.caseInsensitiveCompare(k) != .orderedSame }
            if let v { env[k] = v }
        }
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let inPipe: Pipe?
        if stdin != nil {
            let p = Pipe()
            process.standardInput = p
            inPipe = p
        } else {
            process.standardInput = FileHandle.nullDevice
            inPipe = nil
        }

        let started = ProcessInfo.processInfo.systemUptime
        try process.run()

        let job = IntelNPU.ProcessJob(pid: process.processIdentifier)
        defer { job.close() }

        if let stdin, let inPipe {
            let data = Data(stdin.utf8)
            try? inPipe.fileHandleForWriting.write(contentsOf: data)
            try? inPipe.fileHandleForWriting.close()
        }

        final class DataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Data()
            func set(_ d: Data) { lock.withLock { value = d } }
            func get() -> Data { lock.withLock { value } }
        }
        struct SendableHandle: @unchecked Sendable { let handle: FileHandle }
        struct SendableProc: @unchecked Sendable { let process: Process }

        let outBox = DataBox()
        let errBox = DataBox()
        let readGroup = DispatchGroup()
        let outHandle = SendableHandle(handle: outPipe.fileHandleForReading)
        let errHandle = SendableHandle(handle: errPipe.fileHandleForReading)
        readGroup.enter()
        Thread.detachNewThread {
            defer {
                try? outHandle.handle.close()
                readGroup.leave()
            }
            outBox.set(IntelNPU.readAllData(from: outHandle.handle, limit: 4 << 20))
        }
        readGroup.enter()
        Thread.detachNewThread {
            defer {
                try? errHandle.handle.close()
                readGroup.leave()
            }
            errBox.set(IntelNPU.readAllData(from: errHandle.handle, limit: 2 << 20))
        }

        let exited = DispatchSemaphore(value: 0)
        let procBox = SendableProc(process: process)
        Thread.detachNewThread {
            procBox.process.waitUntilExit()
            exited.signal()
        }

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            job.terminate()
            _ = exited.wait(timeout: .now() + 2)
        }
        _ = readGroup.wait(timeout: .now() + 5)
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - started)
        return CLIResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: outBox.get(), as: UTF8.self),
            stderr: String(decoding: errBox.get(), as: UTF8.self),
            elapsed: elapsed
        )
    }

    private func parseJSONObject(_ text: String) throws -> [String: Any] {
        let data = Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        let raw = try JSONSerialization.jsonObject(with: data)
        return try #require(raw as? [String: Any])
    }

    private func parseJSONLines(_ text: String) throws -> [[String: Any]] {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return try lines.map { line in
            let obj = try JSONSerialization.jsonObject(with: Data(line.utf8))
            return try #require(obj as? [String: Any], "Expected JSON object line, got: \(line)")
        }
    }

    private func makeFakeOpenVINOWorker(in dir: URL, scriptBody: String) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("digup_npu_worker.py")
        try Data(scriptBody.utf8).write(to: script)
        return dir
    }

    // MARK: - Bug #9: 4-digit year date flags & whitespace-guarded size flags

    @Test func dateAndSizeFlagsParseFourDigitYearsAndRejectWhitespace() throws {
        let indexDir = folder.appendingPathComponent("idx-date-size")
        let docsDir = folder.appendingPathComponent("docs-date-size")
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)

        let oldFile = docsDir.appendingPathComponent("report_2024.txt")
        let newFile = docsDir.appendingPathComponent("report_2026.txt")
        try Data("Quarterly summary 2024".utf8).write(to: oldFile)
        try Data("Quarterly summary 2026".utf8).write(to: newFile)

        let store = try IndexStore(directory: indexDir)
        let cal = Calendar.current
        let ts2024 = try #require(cal.date(from: DateComponents(year: 2024, month: 6, day: 15))).timeIntervalSince1970
        let ts2026 = try #require(cal.date(from: DateComponents(year: 2026, month: 6, day: 15))).timeIntervalSince1970

        let oldID = try store.insert(Candidate(
            path: oldFile.path, kind: .doc, size: 500, mtime: ts2024, inode: 1, device: 1
        ))
        try store.finish(oldID, state: "done")

        let newID = try store.insert(Candidate(
            path: newFile.path, kind: .doc, size: 5_000_000, mtime: ts2026, inode: 2, device: 1
        ))
        try store.finish(newID, state: "done")

        // `--before 2026` must mean 2026-01-01 (matching 2024, excluding 2026), NOT 1970-01-01 00:33:46 UTC.
        let beforeRes = try runCLI(["search", "--index", indexDir.path, "--before", "2026", "--json"])
        #expect(beforeRes.exitCode == 0, "stderr: \(beforeRes.stderr)")
        let beforeHits = try #require(try JSONSerialization.jsonObject(with: Data(beforeRes.stdout.utf8)) as? [[String: Any]])
        let beforePaths = Set(beforeHits.compactMap { $0["path"] as? String })
        #expect(beforePaths == [oldFile.path])

        // `--after 2026` must match 2026 only, NOT every file since 1970.
        let afterRes = try runCLI(["search", "--index", indexDir.path, "--after", "2026", "--json"])
        #expect(afterRes.exitCode == 0, "stderr: \(afterRes.stderr)")
        let afterHits = try #require(try JSONSerialization.jsonObject(with: Data(afterRes.stdout.utf8)) as? [[String: Any]])
        let afterPaths = Set(afterHits.compactMap { $0["path"] as? String })
        #expect(afterPaths == [newFile.path])

        // Explicit Unix epoch timestamp fallback (> 2100) still works.
        let mid2025 = try #require(cal.date(from: DateComponents(year: 2025, month: 6, day: 1))).timeIntervalSince1970
        let epochRes = try runCLI(["search", "--index", indexDir.path, "--after", String(Int(mid2025)), "--json"])
        #expect(epochRes.exitCode == 0, "stderr: \(epochRes.stderr)")
        let epochHits = try #require(try JSONSerialization.jsonObject(with: Data(epochRes.stdout.utf8)) as? [[String: Any]])
        #expect(Set(epochHits.compactMap { $0["path"] as? String }) == [newFile.path])

        // Valid size flag works.
        let sizeOK = try runCLI(["search", "--index", indexDir.path, "--min-size", "1mb", "--json"])
        #expect(sizeOK.exitCode == 0, "stderr: \(sizeOK.stderr)")
        let sizeHits = try #require(try JSONSerialization.jsonObject(with: Data(sizeOK.stdout.utf8)) as? [[String: Any]])
        #expect(Set(sizeHits.compactMap { $0["path"] as? String }) == [newFile.path])

        // Embedded whitespace in size or date flags must fail with UsageError (exit 2) instead of silently truncating.
        let badSize = try runCLI(["search", "--index", indexDir.path, "--min-size", "10 mb", "--json"])
        #expect(badSize.exitCode == 2)

        let badDate = try runCLI(["search", "--index", indexDir.path, "--after", "2026 extra", "--json"])
        #expect(badDate.exitCode == 2)
    }

    // MARK: - Bug #10: Inline negation operators (`-ext:`, `-in:`, `-kind:`)

    @Test func searchAcceptsInlineNegationOperatorsAndRejectsUnknownFlags() throws {
        let indexDir = folder.appendingPathComponent("idx-negation")
        let docsDir = folder.appendingPathComponent("docs-negation")
        let archiveDir = docsDir.appendingPathComponent("archive")
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let pdfFile = docsDir.appendingPathComponent("invoice.pdf")
        let txtFile = docsDir.appendingPathComponent("invoice.txt")
        let archivedTxt = archiveDir.appendingPathComponent("invoice_old.txt")
        try Data("invoice pdf".utf8).write(to: pdfFile)
        try Data("invoice txt".utf8).write(to: txtFile)
        try Data("invoice archived".utf8).write(to: archivedTxt)

        let store = try IndexStore(directory: indexDir)
        let now = Date().timeIntervalSince1970
        for (idx, item) in [(pdfFile, FileKind.pdf), (txtFile, FileKind.doc), (archivedTxt, FileKind.doc)].enumerated() {
            let id = try store.insert(Candidate(
                path: item.0.path, kind: item.1, size: 100, mtime: now, inode: UInt64(idx + 1), device: 1
            ))
            try store.finish(id, state: "done")
        }

        let res1 = try runCLI(["search", "--index", indexDir.path, "invoice", "-ext:pdf", "--json"])
        #expect(res1.exitCode == 0, "stderr: \(res1.stderr)")
        let hits1 = try #require(try JSONSerialization.jsonObject(with: Data(res1.stdout.utf8)) as? [[String: Any]])
        let paths1 = Set(hits1.compactMap { $0["path"] as? String })
        #expect(paths1.contains(txtFile.path))
        #expect(!paths1.contains(pdfFile.path))

        let res2 = try runCLI(["search", "--index", indexDir.path, "invoice", "-in:archive", "-kind:pdf", "--json"])
        #expect(res2.exitCode == 0, "stderr: \(res2.stderr)")
        let hits2 = try #require(try JSONSerialization.jsonObject(with: Data(res2.stdout.utf8)) as? [[String: Any]])
        let paths2 = Set(hits2.compactMap { $0["path"] as? String })
        #expect(paths2 == [txtFile.path])

        // Unknown single-dash flags without `:` must still be rejected with exit 2.
        let unknownFlag = try runCLI(["search", "--index", indexDir.path, "-z", "invoice", "--json"])
        #expect(unknownFlag.exitCode == 2)
    }

    // MARK: - Bug #6: `digup doctor` reports error on corrupt index.sqlite

    @Test func doctorReportsErrorOnCorruptSQLiteDatabase() throws {
        let indexDir = folder.appendingPathComponent("idx-corrupt")
        let modelsDir = folder.appendingPathComponent("models-empty")
        try FileManager.default.createDirectory(at: indexDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        try Data("this is definitely not a valid sqlite database".utf8)
            .write(to: indexDir.appendingPathComponent(IndexStore.mainFile))

        let res = try runCLI([
            "doctor", "--fast", "--json",
            "--index", indexDir.path,
            "--models", modelsDir.path,
        ], env: ["DIGUP_INTEL_NPU": "0", "DIGUP_INTEL_GPU": "0"])
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")

        let report = try parseJSONObject(res.stdout)
        let indexDict = try #require(report["index"] as? [String: Any])
        let errStr = indexDict["error"] as? String ?? ""
        #expect(!errStr.isEmpty, "Expected corrupt DB to populate index.error, got: \(indexDict)")

        let checks = try #require(report["checks"] as? [[String: Any]])
        let indexCheck = try #require(checks.first { ($0["id"] as? String) == "index" })
        #expect((indexCheck["status"] as? String) == "error")

        // A 0-byte truncated index.sqlite must also report status == "error" and MUST NOT be mutated by doctor.
        let emptyDir = folder.appendingPathComponent("idx-truncated-zero")
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        let emptyDB = emptyDir.appendingPathComponent(IndexStore.mainFile)
        try Data().write(to: emptyDB)

        let emptyRes = try runCLI([
            "doctor", "--fast", "--json",
            "--index", emptyDir.path,
            "--models", modelsDir.path,
        ], env: ["DIGUP_INTEL_NPU": "0", "DIGUP_INTEL_GPU": "0"])
        #expect(emptyRes.exitCode == 0, "stderr: \(emptyRes.stderr)")

        let emptyReport = try parseJSONObject(emptyRes.stdout)
        let emptyIndexDict = try #require(emptyReport["index"] as? [String: Any])
        let emptyErr = emptyIndexDict["error"] as? String ?? ""
        #expect(!emptyErr.isEmpty, "Expected 0-byte DB to populate index.error, got: \(emptyIndexDict)")
        let emptyChecks = try #require(emptyReport["checks"] as? [[String: Any]])
        let emptyCheck = try #require(emptyChecks.first { ($0["id"] as? String) == "index" })
        #expect((emptyCheck["status"] as? String) == "error")
        #expect(FileFetcher.size(of: emptyDB) == 0, "digup doctor must not mutate a 0-byte truncated index.sqlite")
    }

    // MARK: - #193: OpenVINO Intel GPU aliases, doctor/speed JSON contract, and AUTO probing

    @Test func intelGpuAliasesAndDoctorBenchmarkContract() throws {
        let indexDir = folder.appendingPathComponent("idx-igpu-contract")
        let modelsDir = folder.appendingPathComponent("models-igpu")
        try FileManager.default.createDirectory(at: indexDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)

        var speed = MeasuredCosts.Speed(embedding: 1, ocr: 1, kinds: ["image": 1.2], device: "intel-gpu")
        speed.intelGpuChecked = true
        speed.intelGpuRuntime = IntelNPU.modelInfo.runtime
        speed.benchmark = MeasuredCosts.Benchmark(
            measuredAt: 1_750_000_000,
            intelGpu: MeasuredCosts.DeviceBenchmark(text: 0.04, picture: 0.15, frame: 0.08, screen: 0.25, sound: 0.30, load: 1.4),
            cpu: MeasuredCosts.DeviceBenchmark(text: 0.20, picture: 0.90, frame: 0.50, screen: 1.20, sound: 1.50, load: 0.8),
            intelGpuAgreement: 0.994
        )
        MeasuredCosts.setSpeed(speed, in: indexDir)

        for alias in ["intel-gpu", "intel_gpu", "igpu", "openvino-gpu", "ov-gpu"] {
            let res = try runCLI([
                "doctor", "--fast", "--json",
                "--index", indexDir.path,
                "--models", modelsDir.path,
            ], env: ["DIGUP_DEVICE": alias, "DIGUP_INTEL_NPU": "0", "DIGUP_INTEL_GPU": "0"])
            #expect(res.exitCode == 0, "alias \(alias) failed: \(res.stderr)")
            #expect(!res.stderr.contains("ignoring invalid DIGUP_DEVICE"), "alias \(alias) warned: \(res.stderr)")
            let report = try parseJSONObject(res.stdout)
            #expect((report["active_device"] as? String) == "intel-gpu")
            #expect((report["forced_device"] as? String) == "intel-gpu")
            #expect(report["intel_gpu"] as? [String: Any] != nil)
            #expect(report["vulkan_gpus"] as? [[String: Any]] != nil)
            #expect(report["skipped_intel_vulkan_gpus"] as? [String] != nil)

            let perf = try #require(report["performance"] as? [String: Any])
            #expect((perf["intel_gpu_checked"] as? Bool) == true)
            #expect((perf["intel_gpu_runtime"] as? String) == IntelNPU.modelInfo.runtime)
            let bench = try #require(perf["benchmark"] as? [String: Any])
            let igBench = try #require(bench["intel_gpu"] as? [String: Any])
            #expect((igBench["text_ms"] as? Int) == 40)
            let agreement = try #require(bench["intel_gpu_agreement"] as? Double)
            #expect(abs(agreement - 0.994) < 1e-6)
        }

        // `digup speed --json` also emits `intel_gpu_checked` and `intel_gpu_runtime`.
        let speedRes = try runCLI(["speed", "--json", "--index", indexDir.path], env: ["DIGUP_DEVICE": "igpu"])
        #expect(speedRes.exitCode == 0, "stderr: \(speedRes.stderr)")
        let speedObj = try parseJSONObject(speedRes.stdout)
        #expect((speedObj["device"] as? String) == "intel-gpu")
        #expect((speedObj["intel_gpu_checked"] as? Bool) == true)
        #expect((speedObj["intel_gpu_runtime"] as? String) == IntelNPU.modelInfo.runtime)
    }

    @Test func doctorAutoProbesOpenVINOForIntelGPU() throws {
        guard let python = Self.findPython3() else { return }
        let indexDir = folder.appendingPathComponent("idx-igpu-probe")
        let modelsDir = folder.appendingPathComponent("models-igpu-probe")
        let workerDir = try makeFakeOpenVINOWorker(
            in: folder.appendingPathComponent("fake-ov-probe"),
            scriptBody: """
            import json, sys
            args = sys.argv[1:]
            assert "--probe" in args, f"missing --probe: {args}"
            assert "--device" in args and args[args.index("--device") + 1] == "AUTO", f"expected --device AUTO: {args}"
            print(json.dumps({
                "available": True,
                "devices": ["CPU", "GPU.0"],
                "npu_available": False,
                "gpu_available": True,
                "gpu_device": "GPU.0",
                "gpu_name": "Intel Arc Graphics",
                "gpu_arch": "Xe2",
                "gpu_type": "INTEGRATED",
                "gpu_total_mem_bytes": 8589934592,
                "openvino_version": "2026.4.0",
                "error": "No NPU device found"
            }))
            """
        )
        try FileManager.default.createDirectory(at: indexDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)

        let res = try runCLI([
            "doctor", "--json",
            "--index", indexDir.path,
            "--models", modelsDir.path,
        ], env: [
            "DIGUP_INTEL_NPU": "0",
            "DIGUP_INTEL_GPU": "1",
            "DIGUP_NPU_WORKER_DIR": workerDir.path,
            "DIGUP_NPU_PYTHON": python.path,
        ])
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")

        let report = try parseJSONObject(res.stdout)
        let igpu = try #require(report["intel_gpu"] as? [String: Any])
        #expect((igpu["detected"] as? Bool) == true)
        let gpuProbe = try #require(igpu["probe"] as? [String: Any])
        #expect((gpuProbe["available"] as? Bool) == true)
        #expect((gpuProbe["gpu_name"] as? String) == "Intel Arc Graphics")
        #expect((gpuProbe["device"] as? String) == "GPU.0")
        #expect((gpuProbe["gpu_device"] as? String) == "GPU.0")

        let npu = try #require(report["npu"] as? [String: Any])
        let npuProbe = try #require(npu["probe"] as? [String: Any])
        #expect((npuProbe["available"] as? Bool) == false)

        let checks = try #require(report["checks"] as? [[String: Any]])
        let igpuCheck = try #require(checks.first { ($0["id"] as? String) == "intel_gpu" })
        #expect((igpuCheck["status"] as? String) == "ok")
    }

    // MARK: - #193: `download-model` OpenVINO aliases and forced unavailable error

    @Test func downloadModelOpenVINOAliasesAndForcedUnavailableError() throws {
        // Verify CLI accepts `--openvino`, `--no-openvino`, `--openvino-only` flags.
        let helpRes = try runCLI(["download-model", "--openvino", "--no-openvino", "--openvino-only", "--help"])
        #expect(helpRes.exitCode == 0)

        guard let python = Self.findPython3() else { return }
        let destDir = folder.appendingPathComponent("models-forced-fail")
        let workerDir = try makeFakeOpenVINOWorker(
            in: folder.appendingPathComponent("fake-ov-unavail"),
            scriptBody: """
            import json, sys
            print(json.dumps({
                "available": False,
                "devices": ["CPU"],
                "npu_available": False,
                "gpu_available": False,
                "gpu_error": "Intel OpenCL/Level Zero driver missing",
                "error": "No NPU device found"
            }))
            sys.exit(1)
            """
        )

        let res = try runCLI([
            "download-model", "--openvino-only", "--to", destDir.path,
        ], env: [
            "DIGUP_DEVICE": "intel-gpu",
            "DIGUP_INTEL_NPU": "0",
            "DIGUP_INTEL_GPU": "1",
            "DIGUP_NPU_WORKER_DIR": workerDir.path,
            "DIGUP_NPU_PYTHON": python.path,
        ])
        #expect(res.exitCode == 1)
        let events = try parseJSONLines(res.stdout)
        let probing = events.first { ($0["event"] as? String) == "npu_setup" && ($0["stage"] as? String) == "probing" }
        #expect((probing?["hardware"] as? String) == "Intel GPU")
        let errEvent = try #require(events.last { ($0["event"] as? String) == "error" })
        let msg = errEvent["message"] as? String ?? ""
        #expect(msg.contains("Intel GPU"))
        #expect(msg.contains("Intel OpenCL/Level Zero driver missing"))
    }

    // MARK: - Bug #7b: `ProtocolOutput.isolate()` sets FD_CLOEXEC on POSIX

    #if !os(Windows)
    @Test func protocolOutputIsolateDoesNotLeakStdoutPipeToChildren() throws {
        guard let python = Self.findPython3() else { return }
        let exe = try #require(Self.findDigUpExecutable())
        let indexDir = folder.appendingPathComponent("idx-cloexec")
        let modelsDir = folder.appendingPathComponent("models-cloexec")
        let fdReportFile = folder.appendingPathComponent("child-leaked-fds.json")
        try FileManager.default.createDirectory(at: indexDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)

        // Probe child checks every open fd >= 3 for the parent's protocol stdout pipe inode.
        // Without `F_DUPFD_CLOEXEC` in `ProtocolOutput.isolate()`, `savedStdoutFD` would leak into this child.
        let workerDir = try makeFakeOpenVINOWorker(
            in: folder.appendingPathComponent("fake-ov-cloexec"),
            scriptBody: """
            import json, os, stat
            target_ino = int(os.environ.get("DIGUP_TEST_STDOUT_INO", "0"))
            leaked = []
            if target_ino > 0:
                for fd in range(3, 256):
                    try:
                        st = os.fstat(fd)
                        if stat.S_ISFIFO(st.st_mode) and st.st_ino == target_ino:
                            leaked.append(fd)
                    except OSError:
                        pass
            with open(\(String(reflecting: fdReportFile.path)), "w") as f:
                json.dump({"target_ino": target_ino, "leaked": leaked}, f)
            print(json.dumps({
                "available": True,
                "devices": ["CPU", "GPU.0"],
                "npu_available": False,
                "gpu_available": True,
                "gpu_device": "GPU.0",
                "gpu_name": "Intel Arc Test",
                "openvino_version": "2026.4.0"
            }))
            """
        )

        let outPipe = Pipe()
        let errPipe = Pipe()
        var st = stat()
        #if os(Linux)
        _ = fstat(outPipe.fileHandleForWriting.fileDescriptor, &st)
        let stdoutIno = UInt64(st.st_ino)
        #else
        _ = fstat(outPipe.fileHandleForWriting.fileDescriptor, &st)
        let stdoutIno = UInt64(st.st_ino)
        #endif

        let process = Process()
        process.executableURL = exe
        process.currentDirectoryURL = folder
        process.arguments = [
            "doctor", "--json",
            "--index", indexDir.path,
            "--models", modelsDir.path,
        ]
        var env = ProcessInfo.processInfo.environment.filter {
            $0.key.caseInsensitiveCompare("DIGUP_DEVICE") != .orderedSame
                && $0.key.caseInsensitiveCompare("DIGUP_INTEL_NPU") != .orderedSame
                && $0.key.caseInsensitiveCompare("DIGUP_INTEL_GPU") != .orderedSame
                && $0.key.caseInsensitiveCompare("DIGUP_NPU_WORKER_DIR") != .orderedSame
                && $0.key.caseInsensitiveCompare("DIGUP_NPU_PYTHON") != .orderedSame
        }
        env["DIGUP_INTEL_NPU"] = "0"
        env["DIGUP_INTEL_GPU"] = "1"
        env["DIGUP_NPU_WORKER_DIR"] = workerDir.path
        env["DIGUP_NPU_PYTHON"] = python.path
        env["DIGUP_TEST_STDOUT_INO"] = String(stdoutIno)
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()
        let outData = IntelNPU.readAllData(from: outPipe.fileHandleForReading, limit: 2 << 20)
        _ = IntelNPU.readAllData(from: errPipe.fileHandleForReading, limit: 1 << 20)
        process.waitUntilExit()

        #expect(process.terminationStatus == 0)
        let report = try parseJSONObject(String(decoding: outData, as: UTF8.self))
        #expect((report["event"] as? String) == "doctor")

        let fdReportData = try Data(contentsOf: fdReportFile)
        let fdReport = try #require(try JSONSerialization.jsonObject(with: fdReportData) as? [String: Any])
        let leaked = try #require(fdReport["leaked"] as? [Int])
        #expect(leaked.isEmpty, "Isolated protocol stdout pipe fd leaked into child process without FD_CLOEXEC: \(leaked)")
    }
    #endif

    // MARK: - Bugs #3 & #12: `search-service` ProtocolOutput isolation and clean idle exit

    @Test func searchServiceIsolatesStdoutAndExitsCleanlyOnIdle() throws {
        let exe = try #require(Self.findDigUpExecutable())
        let indexDir = folder.appendingPathComponent("idx-search-svc")
        let docsDir = folder.appendingPathComponent("docs-search-svc")
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)

        let process = Process()
        process.executableURL = exe
        process.arguments = ["search-service", "--index", indexDir.path, "--encoder-idle", "0.25", docsDir.path]
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()

        let job = IntelNPU.ProcessJob(pid: process.processIdentifier)
        defer {
            job.terminate()
            job.close()
        }

        // Send a status request and keep stdin open so idleWatch drives the shutdown (`2 * 0.25s` + 1s sleep).
        try inPipe.fileHandleForWriting.write(contentsOf: Data("{\"id\":1,\"op\":\"status\"}\n".utf8))

        final class Box: @unchecked Sendable { var data = Data() }
        let outBox = Box()
        let readDone = DispatchSemaphore(value: 0)
        struct HandleBox: @unchecked Sendable { let handle: FileHandle }
        let outHandle = HandleBox(handle: outPipe.fileHandleForReading)
        let errHandle = HandleBox(handle: errPipe.fileHandleForReading)
        Thread.detachNewThread {
            defer {
                try? outHandle.handle.close()
                readDone.signal()
            }
            outBox.data = IntelNPU.readAllData(from: outHandle.handle, limit: 1 << 20)
        }
        Thread.detachNewThread {
            _ = IntelNPU.readAllData(from: errHandle.handle, limit: 1 << 20)
            try? errHandle.handle.close()
        }

        let exited = DispatchSemaphore(value: 0)
        struct ProcBox: @unchecked Sendable { let process: Process }
        let procBox = ProcBox(process: process)
        Thread.detachNewThread {
            procBox.process.waitUntilExit()
            exited.signal()
        }

        let waited = exited.wait(timeout: .now() + 8)
        try? inPipe.fileHandleForWriting.close()
        #expect(waited == .success, "search-service did not exit on idle timeout")
        #expect(process.terminationStatus == 0)
        _ = readDone.wait(timeout: .now() + 2)

        let events = try parseJSONLines(String(decoding: outBox.data, as: UTF8.self))
        #expect(events.contains { ($0["event"] as? String) == "ready" })
        #expect(events.contains { ($0["id"] as? Int) == 1 })
        #expect(events.contains { ($0["event"] as? String) == "exit" && ($0["reason"] as? String) == "idle" })
    }

    // MARK: - Bugs #1 & #3: `index-service` resets `SharedEmbedder` on `WorkerError` recovery

    #if !os(Windows)
    @Test func indexServiceRecoversSharedEmbedderAfterBatchWorkerCrash() throws {
        guard let python = Self.findPython3() else { return }
        let indexDir = folder.appendingPathComponent("idx-shared-recovery")
        let docsDir = folder.appendingPathComponent("docs-shared-recovery")
        let workerDir = folder.appendingPathComponent("fake-crash-worker")
        let venvBin = workerDir.appendingPathComponent(".venv/bin")
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: venvBin, withIntermediateDirectories: true)

        // Two valid images so `Indexer.images()` embeds them as a multi-image batch (`ready.count == 2`).
        let srcImage = Self.picturesDir.appendingPathComponent("pattern-o6.jpg")
        let imgA = docsDir.appendingPathComponent("photo_a.jpg")
        let imgB = docsDir.appendingPathComponent("photo_b.jpg")
        try FileManager.default.copyItem(at: srcImage, to: imgA)
        try FileManager.default.copyItem(at: srcImage, to: imgB)

        // Create `.venv/bin/python` executable wrapper invoking system `python3`.
        let wrapper = venvBin.appendingPathComponent("python")
        let escapedPython = python.path.replacingOccurrences(of: "'", with: "'\\''")
        try Data("#!/bin/sh\nexec '\(escapedPython)' \"$@\"\n".utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)

        let spawnsFile = folder.appendingPathComponent("worker-spawns.txt")
        let workerScript = """
        import base64, json, os, struct, sys

        spawns_path = \(String(reflecting: spawnsFile.path))
        count = 0
        if os.path.exists(spawns_path):
            with open(spawns_path, "r") as f:
                count = int(f.read().strip() or "0")
        count += 1
        with open(spawns_path, "w") as f:
            f.write(str(count))

        dim = 768
        info = {
            "model": "test/embeddinggemma-2",
            "revision": "1234567",
            "runtime": "fake-crash-test",
            "dtype": "fp32",
            "dim": dim,
            "text_only": False,
            "load_seconds": 0.01,
        }
        print(json.dumps({"ready": True, "info": info}), flush=True)

        # Unit vector (first component = 1.0)
        vec_bytes = struct.pack("<" + "f" * dim, *([1.0] + [0.0] * (dim - 1)))

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            req = json.loads(line)
            rid = req.get("id")
            op = req.get("op")
            if op == "quit":
                print(json.dumps({"id": rid, "ok": True}), flush=True)
                sys.exit(0)
            if op == "info":
                print(json.dumps({"id": rid, "ok": True, "info": info}), flush=True)
                continue
            inputs = req.get("inputs") or []
            # Crash on the very first multi-image batch to simulate an external worker dying mid-batch.
            if op == "image" and count == 1 and len(inputs) > 1:
                sys.exit(1)
            raw = vec_bytes * len(inputs)
            print(json.dumps({
                "id": rid,
                "ok": True,
                "dim": dim,
                "count": len(inputs),
                "vectors": base64.b64encode(raw).decode("ascii"),
                "errors": [None] * len(inputs),
            }), flush=True)
        """
        try Data(workerScript.utf8).write(to: workerDir.appendingPathComponent("digup_worker.py"))

        // Keep stdin open while `index-service` runs with `--linger 0`; it syncs, indexes both images, emits `idle`,
        // lingers 0 s, and emits `exit` cleanly.
        let exe = try #require(Self.findDigUpExecutable())
        let process = Process()
        process.executableURL = exe
        process.arguments = [
            "index-service",
            "--index", indexDir.path,
            "--backfill",
            "--linger", "0",
            docsDir.path,
        ]
        var env = ProcessInfo.processInfo.environment.filter {
            $0.key.caseInsensitiveCompare("DIGUP_DEVICE") != .orderedSame
                && $0.key.caseInsensitiveCompare("DIGUP_WORKER_DIR") != .orderedSame
        }
        env["DIGUP_WORKER_DIR"] = workerDir.path
        process.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()

        let job = IntelNPU.ProcessJob(pid: process.processIdentifier)
        defer {
            job.terminate()
            job.close()
            try? inPipe.fileHandleForWriting.close()
        }

        final class Box: @unchecked Sendable { var data = Data() }
        struct HandleBox: @unchecked Sendable { let handle: FileHandle }
        struct ProcBox: @unchecked Sendable { let process: Process }
        let outBox = Box()
        let errBox = Box()
        let readGroup = DispatchGroup()
        let outHandle = HandleBox(handle: outPipe.fileHandleForReading)
        let errHandle = HandleBox(handle: errPipe.fileHandleForReading)
        readGroup.enter()
        Thread.detachNewThread {
            defer { try? outHandle.handle.close(); readGroup.leave() }
            outBox.data = IntelNPU.readAllData(from: outHandle.handle, limit: 2 << 20)
        }
        readGroup.enter()
        Thread.detachNewThread {
            defer { try? errHandle.handle.close(); readGroup.leave() }
            errBox.data = IntelNPU.readAllData(from: errHandle.handle, limit: 2 << 20)
        }

        let exited = DispatchSemaphore(value: 0)
        let procBox = ProcBox(process: process)
        Thread.detachNewThread {
            procBox.process.waitUntilExit()
            exited.signal()
        }

        let waited = exited.wait(timeout: .now() + 25)
        try? inPipe.fileHandleForWriting.close()
        _ = readGroup.wait(timeout: .now() + 3)
        let stdoutStr = String(decoding: outBox.data, as: UTF8.self)
        let stderrStr = String(decoding: errBox.data, as: UTF8.self)
        #expect(waited == .success, "index-service timed out; stderr: \(stderrStr)")
        #expect(process.terminationStatus == 0, "stderr: \(stderrStr)\nstdout: \(stdoutStr)")

        // Every stdout line must be valid JSON (ProtocolOutput isolation).
        let events = try parseJSONLines(stdoutStr)
        #expect(events.contains { ($0["event"] as? String) == "idle" })
        #expect(events.contains { ($0["event"] as? String) == "exit" })

        // Verify the dead worker from batch #1 was discarded and a fresh worker was spawned.
        let spawnCount = Int((try String(contentsOf: spawnsFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        #expect(spawnCount >= 2, "Expected SharedEmbedder to reset and spawn a fresh worker after crash (spawns=\(spawnCount))")

        // Both healthy images must be indexed (`state == 'done'`), NOT cascaded into `failed`.
        let store = try IndexStore(directory: indexDir, readOnly: true)
        let counts = try store.counts()
        #expect((counts.byKindAndState["image"]?["done"] ?? 0) == 2, "counts: \(counts.byKindAndState)")
        #expect((counts.byKindAndState["image"]?["failed"] ?? 0) == 0, "counts: \(counts.byKindAndState)")
    }

    // MARK: - #193: `search-service` honors OpenVINO `intel-gpu` from costs.json with explicit `cacheFolder`

    @Test func searchServiceRoutesIntelGPUOpenVINOWithIndexCacheFolder() throws {
        guard let python = Self.findPython3() else { return }
        let indexDir = folder.appendingPathComponent("idx-search-igpu")
        let docsDir = folder.appendingPathComponent("docs-search-igpu")
        let modelDir = folder.appendingPathComponent("fake-ov-model")
        try FileManager.default.createDirectory(at: indexDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)

        // Create non-empty stub files for `ModelFiles.IntelNPU.textFiles` so `queryEncoderFilesReady()` passes.
        for file in ModelFiles.IntelNPU.textFiles {
            let name = URL(fileURLWithPath: file.name).lastPathComponent
            try Data("stub".utf8).write(to: modelDir.appendingPathComponent(name))
        }

        // Persist `device: "intel-gpu"` in `costs.json` WITHOUT setting `DIGUP_DEVICE` to verify
        // `search-service` honors `useOpenVINO` for `.gpu` instead of forcing CPU fallback.
        let speed = MeasuredCosts.Speed(embedding: 1, ocr: 1, kinds: ["image": 1.0], device: "intel-gpu")
        MeasuredCosts.setSpeed(speed, in: indexDir)

        let argvLog = folder.appendingPathComponent("ov-search-argv.json")
        let workerDir = try makeFakeOpenVINOWorker(
            in: folder.appendingPathComponent("fake-ov-search"),
            scriptBody: """
            import base64, json, struct, sys

            with open(\(String(reflecting: argvLog.path)), "w") as f:
                json.dump(sys.argv[1:], f)

            dim = 768
            info = {
                "model": "google/embeddinggemma-2",
                "revision": \(String(reflecting: ModelFiles.IntelNPU.revision)),
                "runtime": "openvino-intel-npu-v2",
                "dtype": "ov-int8+fp32",
                "dim": dim,
                "text_only": True,
                "load_seconds": 0.01,
            }
            print(json.dumps({"ready": True, "info": info}), flush=True)
            vec_bytes = struct.pack("<" + "f" * dim, *([1.0] + [0.0] * (dim - 1)))
            for line in sys.stdin:
                line = line.strip()
                if not line:
                    continue
                req = json.loads(line)
                rid = req.get("id")
                op = req.get("op")
                if op == "quit":
                    print(json.dumps({"id": rid, "ok": True}), flush=True)
                    sys.exit(0)
                if op == "info":
                    print(json.dumps({"id": rid, "ok": True, "info": info}), flush=True)
                    continue
                inputs = req.get("inputs") or []
                print(json.dumps({
                    "id": rid,
                    "ok": True,
                    "dim": dim,
                    "count": len(inputs),
                    "vectors": base64.b64encode(vec_bytes * len(inputs)).decode("ascii"),
                    "errors": [None] * len(inputs),
                }), flush=True)
            """
        )

        let exe = try #require(Self.findDigUpExecutable())
        let process = Process()
        process.executableURL = exe
        process.currentDirectoryURL = folder
        process.arguments = [
            "search-service",
            "--index", indexDir.path,
            docsDir.path,
        ]
        var env = ProcessInfo.processInfo.environment.filter {
            $0.key.caseInsensitiveCompare("DIGUP_DEVICE") != .orderedSame
                && $0.key.caseInsensitiveCompare("DIGUP_WORKER_DIR") != .orderedSame
                && $0.key.caseInsensitiveCompare("DIGUP_NPU_MODEL") != .orderedSame
                && $0.key.caseInsensitiveCompare("DIGUP_NPU_WORKER_DIR") != .orderedSame
                && $0.key.caseInsensitiveCompare("DIGUP_NPU_PYTHON") != .orderedSame
        }
        env["DIGUP_NPU_MODEL"] = modelDir.path
        env["DIGUP_NPU_WORKER_DIR"] = workerDir.path
        env["DIGUP_NPU_PYTHON"] = python.path
        process.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()

        let job = IntelNPU.ProcessJob(pid: process.processIdentifier)
        defer {
            job.terminate()
            job.close()
            try? inPipe.fileHandleForWriting.close()
        }

        // Send `prewarm` first and wait until `id == 1` arrives before sending `quit` (so `quit` doesn't race
        // `shuttingDown = true` ahead of `encoderQueue.async`).
        try inPipe.fileHandleForWriting.write(contentsOf: Data("{\"id\":1,\"op\":\"prewarm\"}\n".utf8))

        final class LineCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var lines: [String] = []
            var errData = Data()
            func append(_ line: String) { lock.withLock { lines.append(line) } }
            func snapshot() -> [String] { lock.withLock { lines } }
        }
        struct HandleBox: @unchecked Sendable { let handle: FileHandle }
        let collector = LineCollector()
        let prewarmDone = DispatchSemaphore(value: 0)
        let readGroup = DispatchGroup()
        let outHandle = HandleBox(handle: outPipe.fileHandleForReading)
        let errHandle = HandleBox(handle: errPipe.fileHandleForReading)

        readGroup.enter()
        Thread.detachNewThread {
            defer { try? outHandle.handle.close(); readGroup.leave() }
            let fd = outHandle.handle.fileDescriptor
            var rawBuf = [UInt8](repeating: 0, count: 4096)
            var buf = Data()
            var signaled = false
            while true {
                let n = read(fd, &rawBuf, rawBuf.count)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                buf.append(contentsOf: rawBuf[0..<n])
                while let nl = buf.firstIndex(of: 0x0A) {
                    let lineData = buf[..<nl]
                    buf.removeSubrange(...nl)
                    let line = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !line.isEmpty else { continue }
                    collector.append(line)
                    if !signaled,
                       let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                       (obj["id"] as? Int) == 1 {
                        signaled = true
                        prewarmDone.signal()
                    }
                }
            }
            if !signaled { prewarmDone.signal() }
        }
        readGroup.enter()
        Thread.detachNewThread {
            defer { try? errHandle.handle.close(); readGroup.leave() }
            collector.errData = IntelNPU.readAllData(from: errHandle.handle, limit: 1 << 20)
        }

        let gotPrewarm = prewarmDone.wait(timeout: .now() + 15)
        try? inPipe.fileHandleForWriting.write(contentsOf: Data("{\"id\":2,\"op\":\"quit\"}\n".utf8))
        try? inPipe.fileHandleForWriting.close()

        let exited = DispatchSemaphore(value: 0)
        struct ProcBox: @unchecked Sendable { let process: Process }
        let procBox = ProcBox(process: process)
        Thread.detachNewThread {
            procBox.process.waitUntilExit()
            exited.signal()
        }
        let waited = exited.wait(timeout: .now() + 10)
        _ = readGroup.wait(timeout: .now() + 3)

        let stdoutStr = collector.snapshot().joined(separator: "\n")
        let stderrStr = String(decoding: collector.errData, as: UTF8.self)
        #expect(gotPrewarm == .success, "prewarm timed out; stderr: \(stderrStr)\nstdout: \(stdoutStr)")
        #expect(waited == .success, "search-service quit timed out; stderr: \(stderrStr)")
        #expect(process.terminationStatus == 0, "stderr: \(stderrStr)\nstdout: \(stdoutStr)")

        let events = try parseJSONLines(stdoutStr)
        let prewarmReply = try #require(events.first { ($0["id"] as? Int) == 1 })
        #expect((prewarmReply["ok"] as? Bool) == true)
        #expect((prewarmReply["encoder"] as? String) == "ready", "events: \(stdoutStr)\nstderr: \(stderrStr)")

        let argvData = try Data(contentsOf: argvLog)
        let argv = try #require(try JSONSerialization.jsonObject(with: argvData) as? [String])
        let deviceIdx = try #require(argv.firstIndex(of: "--device"), "Missing --device in argv: \(argv)")
        #expect(argv[deviceIdx + 1] == "GPU")
        let cacheIdx = try #require(argv.firstIndex(of: "--cache-dir"), "Missing --cache-dir in argv: \(argv)")
        let expectedCache = IntelNPU.cacheDirectory(in: indexDir).standardizedFileURL.path
        #expect(URL(fileURLWithPath: argv[cacheIdx + 1]).standardizedFileURL.path == expectedCache)
    }
    #endif

    @Test func retryFailedRootRequeuesAllFailedUnderGivenRoots() throws {
        let indexDir = folder.appendingPathComponent("retry-root-idx")
        let rootA = folder.appendingPathComponent("rootA")
        let rootB = folder.appendingPathComponent("rootB")
        let rootC = folder.appendingPathComponent("rootC")
        for dir in [rootA, rootB, rootC] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let store = try IndexStore(directory: indexDir)
        let fA = try store.insert(Candidate(
            path: rootA.appendingPathComponent("a.pdf").path,
            kind: .pdf, size: 100, mtime: 1, inode: 1, device: 1
        ))
        let fB = try store.insert(Candidate(
            path: rootB.appendingPathComponent("b.jpg").path,
            kind: .image, size: 200, mtime: 2, inode: 2, device: 1
        ))
        let fC = try store.insert(Candidate(
            path: rootC.appendingPathComponent("c.txt").path,
            kind: .doc, size: 300, mtime: 3, inode: 3, device: 1
        ))
        try store.finish(fA, state: "failed", detail: "corrupt")
        try store.finish(fB, state: "failed", detail: "decode error")
        try store.finish(fC, state: "failed", detail: "unreadable")

        let res = try runCLI([
            "retry-failed", "--index", indexDir.path,
            "--root", rootA.path, "--root", rootB.path, "--json",
        ])
        #expect(res.exitCode == 0, "stderr: \(res.stderr)\nstdout: \(res.stdout)")
        let payload = try parseJSONObject(res.stdout)
        #expect((payload["ok"] as? Bool) == true)
        #expect((payload["requeued"] as? Int) == 2)
        #expect((payload["code"] as? Bool) == false)

        let remaining = try store.failedFilesDetailed()
        #expect(remaining.total == 1)
        #expect(remaining.items.map(\.id) == [fC])
    }

    // MARK: - Search Ranking Overhaul: `-word` / `-"phrase"` negation & `digup eval` reporting/diff

    @Test func searchSupportsNegatedWordsAndQuotedExcludedPhrases() throws {
        let indexDir = folder.appendingPathComponent("idx-cli-excl")
        let docsDir = folder.appendingPathComponent("docs-cli-excl")
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)

        let keepFile = docsDir.appendingPathComponent("keep.txt")
        let dropWordFile = docsDir.appendingPathComponent("drop_word.txt")
        let dropPhraseFile = docsDir.appendingPathComponent("drop_phrase.txt")
        let now = Date().timeIntervalSince1970

        let store = try IndexStore(directory: indexDir)
        let rows: [(URL, String, UInt64)] = [
            (keepFile, "tokyo flight haneda terminal", 1),
            (dropWordFile, "tokyo flight kamakura daytrip", 2),
            (dropPhraseFile, "tokyo flight old version archived", 3),
        ]
        for (url, text, inode) in rows {
            try Data(text.utf8).writeReplacing(url)
            let id = try store.insert(Candidate(path: url.path, kind: .doc, size: Int64(text.utf8.count),
                                                mtime: now, inode: inode, device: 1))
            try store.addSegment(file: id, kind: .chunk, modality: .none, loc: 1, text: text)
            try store.finish(id, state: "done")
        }

        let res = try runCLI([
            "search", "--index", indexDir.path,
            "tokyo", "flight", "-kamakura", "-\"old version\"", "--json",
        ])
        #expect(res.exitCode == 0, "stderr: \(res.stderr)\nstdout: \(res.stdout)")
        let hits = try #require(try JSONSerialization.jsonObject(with: Data(res.stdout.utf8)) as? [[String: Any]])
        let paths = Set(hits.compactMap { $0["path"] as? String })
        #expect(paths == [keepFile.path])
    }

    @Test func evalSupportsJSONSaveDiffAndFailOnRegression() throws {
        let indexDir = folder.appendingPathComponent("idx-cli-eval")
        let docsDir = folder.appendingPathComponent("docs-cli-eval")
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)

        let alphaFile = docsDir.appendingPathComponent("alpha.txt")
        let betaFile = docsDir.appendingPathComponent("beta.txt")
        let gammaFile = docsDir.appendingPathComponent("gamma.txt")
        let now = Date().timeIntervalSince1970

        let store = try IndexStore(directory: indexDir)
        let rows: [(URL, String, UInt64)] = [
            (alphaFile, "quarterly budget report alpha", 1),
            (betaFile, "annual roadmap milestone beta", 2),
            (gammaFile, "sailing engine impeller gamma", 3),
        ]
        for (url, text, inode) in rows {
            try Data(text.utf8).writeReplacing(url)
            let id = try store.insert(Candidate(path: url.path, kind: .doc, size: Int64(text.utf8.count),
                                                mtime: now, inode: inode, device: 1))
            try store.addSegment(file: id, kind: .chunk, modality: .none, loc: 1, text: text)
            try store.finish(id, state: "done")
        }

        func writeEval(_ filename: String, queries: [[String: Any]]) throws -> URL {
            let url = folder.appendingPathComponent(filename)
            let payload: [String: Any] = ["base": docsDir.path, "queries": queries]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted])
            try data.writeReplacing(url)
            return url
        }

        let baselineEval = try writeEval("eval-baseline.json", queries: [
            ["q": "quarterly budget", "expect": ["alpha.txt"], "tag": "core"],
            ["q": "annual roadmap", "expect": ["beta.txt"], "tag": "core"],
            ["q": "quantum entanglement", "expect": [], "tag": "negative"],
        ])
        let baselineReportURL = folder.appendingPathComponent("baseline-report.json")

        let saveRes = try runCLI([
            "eval", baselineEval.path,
            "--index", indexDir.path,
            "--json",
            "--save", baselineReportURL.path,
        ])
        #expect(saveRes.exitCode == 0, "stderr: \(saveRes.stderr)\nstdout: \(saveRes.stdout)")
        let report = try JSONDecoder().decode(EvalReport.self, from: Data(saveRes.stdout.utf8))
        #expect(report.schemaVersion == 1)
        #expect(report.positive.count == 2)
        #expect(report.positive.rAt1 == 1.0)
        #expect(report.negative?.count == 1)
        #expect(report.negative?.fpr == 0.0)
        #expect(report.negative?.zeroResultAcc == 1.0)
        #expect(FileManager.default.fileExists(atPath: baselineReportURL.path))

        // Self-diff with `--fail-on-regression` exits 0 and prints PASS.
        let sameRes = try runCLI([
            "eval", baselineEval.path,
            "--index", indexDir.path,
            "--json",
            "--diff", baselineReportURL.path,
            "--fail-on-regression",
        ])
        #expect(sameRes.exitCode == 0, "stderr: \(sameRes.stderr)\nstdout: \(sameRes.stdout)")
        #expect(sameRes.stderr.contains("PASS"))

        // Regressed eval (same query strings, mismatched expected file for first query -> rAt1 drops 1.0 -> 0.5).
        let regressedEval = try writeEval("eval-regressed.json", queries: [
            ["q": "quarterly budget", "expect": ["gamma.txt"], "tag": "core"],
            ["q": "annual roadmap", "expect": ["beta.txt"], "tag": "core"],
            ["q": "quantum entanglement", "expect": [], "tag": "negative"],
        ])
        let failRes = try runCLI([
            "eval", regressedEval.path,
            "--index", indexDir.path,
            "--json",
            "--diff", baselineReportURL.path,
            "--fail-on-regression",
        ])
        #expect(failRes.exitCode == 1, "stderr: \(failRes.stderr)\nstdout: \(failRes.stdout)")
        let failReport = try JSONDecoder().decode(EvalReport.self, from: Data(failRes.stdout.utf8))
        #expect(failReport.positive.rAt1 == 0.5)
        #expect(failRes.stderr.contains("FAIL"))

        // Widening `--max-drop` tolerates the drop and exits 0.
        let toleratedRes = try runCLI([
            "eval", regressedEval.path,
            "--index", indexDir.path,
            "--json",
            "--diff", baselineReportURL.path,
            "--max-drop", "0.6",
            "--fail-on-regression",
        ])
        #expect(toleratedRes.exitCode == 0, "stderr: \(toleratedRes.stderr)\nstdout: \(toleratedRes.stdout)")

        // `--fail-on-regression` without `--diff` fails validation (exit 2).
        let invalidRes = try runCLI([
            "eval", baselineEval.path,
            "--index", indexDir.path,
            "--fail-on-regression",
        ])
        #expect(invalidRes.exitCode == 2)
    }
}
