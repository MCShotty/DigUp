import DigUpKit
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

/// Ends the indexing helper when reading or embedding one file runs away. Apple's PDF text extraction has grown without
/// end on a page of some PDFs (30 GB in 3.5 minutes, never returning), and nothing stops code like that from outside
/// but ending the process. Every second the watchdog looks at the helper's memory (plus any child `EmbeddingWorker`'s
/// resident memory) and at how much awake time the active file (`Indexer.nowCommitting` / `Indexer.nowReading`) has
/// taken. Past `memoryLimit`, or past `timeLimit` on one file, it writes down the file and why (`StoppedFile`) and
/// exits with `StoppedFile.exitCode`: the app starts a new helper, which marks that file as one that couldn't be read
/// and goes on.
final class Watchdog: @unchecked Sendable {
    let memoryLimit: UInt64
    let timeLimit: TimeInterval
    let note: URL

    /// Half the Mac's memory, but at least 4 GB and at most 8 GB: indexing peaks at 1–3 GB on the biggest files.
    static var defaultMemoryLimit: UInt64 {
        min(8 << 30, max(4 << 30, ProcessInfo.processInfo.physicalMemory / 2))
    }

    /// Reading one file never takes this long: an hour of 4K video is minutes, a long book is read 30 pages a step.
    static let defaultTimeLimit: TimeInterval = 15 * 60

    init(folder: URL, memoryLimit: UInt64 = Watchdog.defaultMemoryLimit,
         timeLimit: TimeInterval = Watchdog.defaultTimeLimit) {
        self.memoryLimit = memoryLimit
        self.timeLimit = timeLimit
        note = StoppedFile.location(in: folder)
    }

    /// Monotonic clock that advances ONLY while the computer is awake (pauses during laptop lid sleep / suspend).
    static func awakeUptime() -> Double {
        #if canImport(Darwin)
        return Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
        #elseif os(Linux)
        var ts = timespec()
        if clock_gettime(CLOCK_MONOTONIC, &ts) == 0 {
            return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
        }
        return ProcessInfo.processInfo.systemUptime
        #elseif os(Windows)
        var ticks: ULONGLONG = 0
        if QueryUnbiasedInterruptTime(&ticks) {
            return Double(ticks) / 1e7
        }
        return ProcessInfo.processInfo.systemUptime
        #else
        return ProcessInfo.processInfo.systemUptime
        #endif
    }

    func start() {
        Thread.detachNewThread { [self] in
            var readingTracked: (path: String, since: Date, awakeStart: Double, baseFootprint: UInt64)?
            var committingTracked: (path: String, since: Date, awakeStart: Double)?
            while true {
                Thread.sleep(forTimeInterval: 1)
                let nowAwake = Self.awakeUptime()
                let nowReading = Indexer.readingState
                let nowCommitting = Indexer.nowCommitting
                let currentFootprint = Self.footprint()

                if let nowReading {
                    if readingTracked?.path != nowReading.path || readingTracked?.since != nowReading.since {
                        let initial = min(1.0, max(0.0, Date().timeIntervalSince(nowReading.since)))
                        let baseFootprint = nowReading.baselineFootprint ?? currentFootprint ?? 0
                        readingTracked = (nowReading.path, nowReading.since, nowAwake - initial, baseFootprint)
                    }
                } else {
                    readingTracked = nil
                }

                if let nowCommitting {
                    if committingTracked?.path != nowCommitting.path || committingTracked?.since != nowCommitting.since {
                        let initial = min(1.0, max(0.0, Date().timeIntervalSince(nowCommitting.since)))
                        committingTracked = (nowCommitting.path, nowCommitting.since, nowAwake - initial)
                    }
                } else {
                    committingTracked = nil
                }

                if let footprint = currentFootprint, footprint > memoryLimit {
                    // When prefetched extraction spikes memory significantly while a previous batch is committing,
                    // blame the reading file rather than the innocent committing batch.
                    let blamedPath: String?
                    if let reading = readingTracked, committingTracked != nil,
                       footprint > reading.baseFootprint,
                       footprint - reading.baseFootprint > (256 << 20) {
                        blamedPath = reading.path
                    } else {
                        blamedPath = committingTracked?.path ?? readingTracked?.path ?? Indexer.activeFile?.path
                    }
                    stop(blamedPath, why: "needed more than \(Self.size(memoryLimit)) of memory to read")
                }

                if let committing = committingTracked, nowAwake - committing.awakeStart > timeLimit {
                    let limit = timeLimit >= 120 ? "\(Int(timeLimit / 60)) minutes" : "\(Int(timeLimit)) seconds"
                    stop(committing.path, why: "took more than \(limit) to read")
                }
                if let reading = readingTracked, nowAwake - reading.awakeStart > timeLimit {
                    let limit = timeLimit >= 120 ? "\(Int(timeLimit / 60)) minutes" : "\(Int(timeLimit)) seconds"
                    stop(reading.path, why: "took more than \(limit) to read")
                }
            }
        }
    }

    private func stop(_ path: String?, why: String) -> Never {
        ParentWatch.terminateRegisteredChildren()
        MediaExtractorControl.terminateActive()
        EmbeddingWorker.terminateActive()
        StoppedFile(path: path, why: why).write(to: note)
        // Write watchdog error lock-free via ProtocolOutput so a wedged thread holding ProtocolOutput.lock cannot block exit.
        let message = "watchdog: \(why): \(path ?? "no file being read")"
        ProtocolOutput.writeUnblockedError(message: message)
        #if os(Windows)
        _ = TerminateProcess(GetCurrentProcess(), UINT(StoppedFile.exitCode))
        _exit(StoppedFile.exitCode)
        #else
        _exit(StoppedFile.exitCode)
        #endif
    }

    private static func size(_ bytes: UInt64) -> String {
        bytes >= 1 << 30 ? String(format: "%.0f GB", Double(bytes) / Double(1 << 30)) : "\(bytes >> 20) MB"
    }

    /// This process's memory plus any live child `EmbeddingWorker` processes (e.g. Intel NPU Python/OpenVINO worker).
    static func footprint() -> UInt64? {
        guard var total = selfFootprint() else { return nil }
        for pid in EmbeddingWorker.activeProcessIDs() {
            if let child = processFootprint(pid: pid) {
                total &+= child
            }
        }
        return total
    }

    /// This process's memory as Activity Monitor counts it: its footprint on a Mac, resident/private memory on Linux/Windows.
    private static func selfFootprint() -> UInt64? {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
        #elseif os(Linux)
        return linuxRSS(statmPath: "/proc/self/statm")
        #elseif os(Windows)
        return windowsProcessMemory(handle: GetCurrentProcess())
        #else
        return nil
        #endif
    }

    private static func processFootprint(pid: Int32) -> UInt64? {
        guard pid > 0 else { return nil }
        #if canImport(Darwin)
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        return result == 0 ? info.ri_phys_footprint : nil
        #elseif os(Linux)
        return linuxRSS(statmPath: "/proc/\(pid)/statm")
        #elseif os(Windows)
        let access = DWORD(PROCESS_QUERY_LIMITED_INFORMATION) | DWORD(0x0010) // PROCESS_VM_READ
        let handle = OpenProcess(access, false, DWORD(pid))
            ?? OpenProcess(DWORD(PROCESS_QUERY_LIMITED_INFORMATION), false, DWORD(pid))
        guard let handle else { return nil }
        defer { _ = CloseHandle(handle) }
        return windowsProcessMemory(handle: handle)
        #else
        return nil
        #endif
    }

    #if os(Linux)
    private static func linuxRSS(statmPath: String) -> UInt64? {
        guard let statm = try? String(contentsOfFile: statmPath, encoding: .utf8),
              let pages = statm.split(separator: " ").dropFirst().first.flatMap({ UInt64($0) }) else { return nil }
        return pages * UInt64(getpagesize())
    }
    #endif

    #if os(Windows)
    private static func windowsProcessMemory(handle: HANDLE?) -> UInt64? {
        guard let handle else { return nil }
        var counters = PROCESS_MEMORY_COUNTERS_EX()
        let size = DWORD(MemoryLayout<PROCESS_MEMORY_COUNTERS_EX>.size)
        counters.cb = size
        let ok = withUnsafeMutablePointer(to: &counters) { ptr in
            ptr.withMemoryRebound(to: PROCESS_MEMORY_COUNTERS.self, capacity: 1) {
                K32GetProcessMemoryInfo(handle, $0, size)
            }
        }
        guard ok else { return nil }
        return max(UInt64(counters.WorkingSetSize), UInt64(counters.PrivateUsage))
    }
    #endif
}

/// The file a helper stopped on (`Watchdog`), written beside the index for the next helper.
struct StoppedFile: Codable {
    /// The exit status that says "a file was stopped: start a new helper" (EX_TEMPFAIL).
    static let exitCode: Int32 = 75

    let path: String?
    let why: String

    static func location(in folder: URL) -> URL {
        folder.appendingPathComponent("stopped-file.json")
    }

    func write(to url: URL) {
        try? JSONEncoder().encode(self).writeReplacing(url)
    }

    /// Reads the note an earlier helper left without removing it.
    static func peek(from folder: URL) -> StoppedFile? {
        let url = location(in: folder)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(StoppedFile.self, from: data)
    }

    /// The note an earlier helper left, removed as it's read.
    static func take(from folder: URL) -> StoppedFile? {
        let url = location(in: folder)
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.removeItem(at: url)
        return try? JSONDecoder().decode(StoppedFile.self, from: data)
    }
}
