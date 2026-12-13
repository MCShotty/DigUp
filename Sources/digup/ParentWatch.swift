import DigUpKit
import Foundation

/// The commands an app runs as its helpers (`index-service`, `worker`, `search-service`, `download-model`,
/// `estimate --json`, `speed --json`, `doctor --json`) end when the app does. They stop when their stdin closes, but
/// only between jobs, and some read no stdin at all: after a quit, a force quit or a crash, one could go on walking
/// folders or sit in a file for minutes with no one listening. On a Mac the kernel says when the parent exits; on Linux
/// it's checked every second (`prctl` can't be called from Swift). Not on Windows yet, where the shell ends its helpers
/// itself.
///
/// It terminates active child processes and exits with `_exit`, as a kill would: there's no one to report to, and a job
/// cut short is simply done again (SQLite keeps the index whole; the next helper clears the scratch folder).
enum ParentWatch {
    #if os(macOS)
    nonisolated(unsafe) private static var source: DispatchSourceProcess?
    #endif

    #if os(macOS) || os(Linux)
    private static func terminateAndExit() -> Never {
        MediaExtractorControl.terminateActive()
        EmbeddingWorker.terminateActive()
        _exit(0)
    }
    #endif

    static func start() {
        #if os(macOS)
        let parent = getppid()
        guard parent != 1 else { terminateAndExit() }   // launchd took it in: the app is gone already
        let source = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit,
                                                      queue: .global(qos: .utility))
        source.setEventHandler { terminateAndExit() }
        source.resume()
        self.source = source
        if getppid() != parent { terminateAndExit() }   // it went before the watch began
        #elseif os(Linux)
        let parent = getppid()
        guard parent != 1 else { terminateAndExit() }
        Thread.detachNewThread {
            while getppid() == parent { Thread.sleep(forTimeInterval: 1) }
            terminateAndExit()
        }
        #endif
    }
}
