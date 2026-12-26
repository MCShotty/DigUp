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

/// The commands an app runs as its helpers (`index-service`, `worker`, `search-service`, `download-model`,
/// `estimate --json`, `speed --json`, `doctor --json`) end when the app does. They stop when their stdin closes, but
/// only between jobs, and some read no stdin at all: after a quit, a force quit or a crash, one could go on walking
/// folders or sit in a file for minutes with no one listening. On a Mac the kernel says when the parent exits; on Linux
/// it's checked every second (`getppid()` / `DIGUP_PARENT_PID`, without aborting when run directly under PID 1 in a
/// container); on Windows a background thread waits on `OpenProcess(SYNCHRONIZE)` via `WaitForSingleObject`.
///
/// It terminates active child processes and exits with `_exit`, as a kill would: there's no one to report to, and a job
/// cut short is simply done again (SQLite keeps the index whole; the next helper clears the scratch folder).
enum ParentWatch {
    #if os(macOS)
    nonisolated(unsafe) private static var source: DispatchSourceProcess?
    #endif

    private static let childrenLock = NSLock()
    nonisolated(unsafe) private static var activeChildren: [ObjectIdentifier: IntelNPU.ProcessJob] = [:]

    /// Registers a transient helper subprocess (such as `curl` or `speed --measure-only`) so `ParentWatch` or
    /// `Watchdog` terminates it cleanly if the helper exits abruptly.
    static func registerChild(_ job: IntelNPU.ProcessJob) {
        childrenLock.withLock { activeChildren[ObjectIdentifier(job)] = job }
    }

    static func unregisterChild(_ job: IntelNPU.ProcessJob) {
        _ = childrenLock.withLock { activeChildren.removeValue(forKey: ObjectIdentifier(job)) }
    }

    static func terminateRegisteredChildren() {
        let jobs = childrenLock.withLock { Array(activeChildren.values) }
        for job in jobs {
            job.terminate()
        }
    }

    private static func expectedParentPID() -> Int32? {
        guard let raw = IntelNPUBootstrap.envValue("DIGUP_PARENT_PID")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let pid = Int32(raw), pid > 1 else {
            return nil
        }
        return pid
    }

    private static func terminateAndExit() -> Never {
        terminateRegisteredChildren()
        MediaExtractorControl.terminateActive()
        EmbeddingWorker.terminateActive()
        #if os(Windows)
        _ = TerminateProcess(GetCurrentProcess(), UINT(0))
        _exit(0)
        #else
        _exit(0)
        #endif
    }

    #if os(Windows)
    private static func currentParentPIDWindows() -> DWORD? {
        // PROCESS_BASIC_INFORMATION on 64-bit Windows: 6 pointer-sized fields; InheritedFromUniqueProcessId is index 5.
        typealias NtQueryFn = @convention(c) (
            HANDLE?, UInt32, UnsafeMutableRawPointer?, ULONG, UnsafeMutablePointer<ULONG>?
        ) -> Int32
        guard let mod = "ntdll.dll".withCString(encodedAs: UTF16.self, { GetModuleHandleW($0) }),
              let sym = GetProcAddress(mod, "NtQueryInformationProcess") else {
            return nil
        }
        let query = unsafeBitCast(sym, to: NtQueryFn.self)
        var info = [UInt](repeating: 0, count: 6)
        var returned: ULONG = 0
        let status = info.withUnsafeMutableBytes { buf in
            query(GetCurrentProcess(), 0, buf.baseAddress, ULONG(buf.count), &returned)
        }
        guard status >= 0, info[5] > 0, info[5] <= UInt(DWORD.max) else { return nil }
        return DWORD(info[5])
    }
    #endif

    static func start() {
        #if os(macOS)
        let explicit = expectedParentPID()
        let parent = explicit ?? getppid()
        if explicit == nil && parent == 1 {
            terminateAndExit()   // launchd took it in: the app is gone already
        }
        let source = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit,
                                                      queue: .global(qos: .utility))
        source.setEventHandler { terminateAndExit() }
        source.resume()
        self.source = source
        if let explicit {
            if kill(explicit, 0) != 0 && errno == ESRCH { terminateAndExit() }
        } else if getppid() != parent {
            terminateAndExit()   // it went before the watch began
        }
        #elseif os(Linux)
        if let expected = expectedParentPID() {
            let initialParent = getppid()
            Thread.detachNewThread {
                while true {
                    if initialParent == expected && getppid() != expected {
                        terminateAndExit()
                    }
                    if kill(expected, 0) != 0 && errno == ESRCH {
                        terminateAndExit()
                    }
                    Thread.sleep(forTimeInterval: 1)
                }
            }
            return
        }
        let parent = getppid()
        // In containers and CI environments processes are commonly spawned directly under PID 1;
        // do not self-abort when initial ppid is already 1 without an explicit DIGUP_PARENT_PID.
        guard parent > 1 else { return }
        Thread.detachNewThread {
            while getppid() == parent { Thread.sleep(forTimeInterval: 1) }
            terminateAndExit()
        }
        #elseif os(Windows)
        let targetPID: DWORD
        if let explicit = expectedParentPID() {
            targetPID = DWORD(explicit)
        } else if let inherited = currentParentPIDWindows(), inherited > 4 {
            targetPID = inherited
        } else {
            return
        }
        let synchronizeAccess: DWORD = 0x0010_0000 // SYNCHRONIZE
        guard let handle = OpenProcess(synchronizeAccess, false, targetPID) else {
            if GetLastError() == DWORD(ERROR_INVALID_PARAMETER) {
                terminateAndExit()
            }
            return
        }
        let box = HandleBox(handle)
        Thread.detachNewThread {
            let result = WaitForSingleObject(box.handle, DWORD(0xFFFF_FFFF)) // INFINITE
            _ = CloseHandle(box.handle)
            if result == DWORD(0) { // WAIT_OBJECT_0
                terminateAndExit()
            }
        }
        #endif
    }

    #if os(Windows)
    private struct HandleBox: @unchecked Sendable {
        let handle: HANDLE
        init(_ handle: HANDLE) { self.handle = handle }
    }
    #endif
}
