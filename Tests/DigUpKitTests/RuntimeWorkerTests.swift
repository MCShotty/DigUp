import Foundation
import Testing
@testable import DigUpKit

/// Unit tests for FileFetcher HTTP validation/cancellation and EmbeddingWorker IPC/lifecycle fixes.
@Suite(.serialized) final class RuntimeWorkerTests {
    let folder: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = caches.appendingPathComponent("DigUpRuntimeWorkerTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: FileFetcher validation & cancellation

    @Test func fileFetcherRejectsCaptivePortal200WithoutDeletingPartial() {
        let decision = FileFetcher.validateResponse(
            status: 200,
            expectedContentLength: 2048,
            contentRange: nil,
            written: 50_000_000,
            fileBytes: 554_821_024,
            host: "huggingface.co"
        )
        guard case .reject(let message, let retry, let deletePartial) = decision else {
            Issue.record("expected captive portal 200 with mismatched length to be rejected")
            return
        }
        #expect(retry == true)
        #expect(deletePartial == false)
        #expect(message.contains("huggingface.co"))
        #expect(message.contains("2048"))
    }

    @Test func fileFetcherAcceptsValid200And206AndRejectsInvalidRanges() {
        // Matching 200 resets offset to 0.
        #expect(
            FileFetcher.validateResponse(
                status: 200, expectedContentLength: 1000, contentRange: nil,
                written: 200, fileBytes: 1000, host: "cdn.example.com"
            ) == .accept(offset: 0)
        )
        // Matching 206 keeps resumed offset.
        #expect(
            FileFetcher.validateResponse(
                status: 206, expectedContentLength: 800, contentRange: "bytes 200-999/1000",
                written: 200, fileBytes: 1000, host: "cdn.example.com"
            ) == .accept(offset: 200)
        )
        // Wrong total size in Content-Range deletes partial and retries.
        #expect(
            FileFetcher.validateResponse(
                status: 206, expectedContentLength: 800, contentRange: "bytes 200-999/2000",
                written: 200, fileBytes: 1000, host: "cdn.example.com"
            ) == .reject(message: "The download couldn't resume", retry: true, deletePartial: true)
        )
        // Mismatched expectedContentLength on 206 deletes partial and retries.
        #expect(
            FileFetcher.validateResponse(
                status: 206, expectedContentLength: 500, contentRange: "bytes 200-999/1000",
                written: 200, fileBytes: 1000, host: "cdn.example.com"
            ) == .reject(message: "The download couldn't resume", retry: true, deletePartial: true)
        )
        // HTTP 416 deletes partial and marks retryable.
        #expect(
            FileFetcher.validateResponse(
                status: 416, expectedContentLength: 0, contentRange: "bytes */1000",
                written: 1000, fileBytes: 1000, host: "github.com"
            ) == .reject(message: "The download couldn't resume", retry: true, deletePartial: true)
        )
        // Real host is used in error text (not hardcoded Hugging Face).
        #expect(
            FileFetcher.validateResponse(
                status: 503, expectedContentLength: -1, contentRange: nil,
                written: 0, fileBytes: 1000, host: "github.com"
            ) == .reject(message: "github.com answered 503", retry: true, deletePartial: false)
        )
        #expect(
            FileFetcher.validateResponse(
                status: 404, expectedContentLength: -1, contentRange: nil,
                written: 0, fileBytes: 1000, host: "github.com"
            ) == .reject(message: "github.com answered 404", retry: false, deletePartial: false)
        )
    }

    @Test func fileFetcherCancelBeforeStartSuppressesDone() {
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() { lock.withLock { value = true } }
            func get() -> Bool { lock.withLock { value } }
        }
        let called = Flag()
        let file = ModelFiles.File(
            name: "tiny.bin",
            bytes: 0,
            sha256: String(repeating: "0", count: 64),
            directURL: URL(string: "https://example.invalid/tiny.bin")!
        )
        let fetcher = FileFetcher(
            file: file,
            folder: folder,
            progress: { _ in called.set() },
            waiting: { called.set() },
            done: { _ in called.set() }
        )
        fetcher.cancel()
        fetcher.start()
        #expect(called.get() == false)
    }

    // MARK: WorkerConfig & cache/log helpers

    @Test func workerConfigFromEnvironmentIgnoresEmptyVar() throws {
        #expect(try WorkerConfig.fromEnvironment(environment: [:]) == nil)
        #expect(try WorkerConfig.fromEnvironment(environment: ["DIGUP_WORKER_DIR": ""]) == nil)
        #expect(try WorkerConfig.fromEnvironment(environment: ["DIGUP_WORKER_DIR": "   "]) == nil)
    }

    @Test func modelIsCachedRespectsHFHomeAndRejectsEmptySnapshots() throws {
        let hfHome = folder.appendingPathComponent("hf-home")
        let env = ["HF_HUB_CACHE": "", "HF_HOME": hfHome.path]
        let snapshots = hfHome.appendingPathComponent("hub/models--google--embeddinggemma-2/snapshots")
        try FileManager.default.createDirectory(at: snapshots, withIntermediateDirectories: true)

        // Empty snapshots directory must return false.
        #expect(EmbeddingWorker.modelIsCached("google/embeddinggemma-2", environment: env) == false)

        // Empty snapshot revision folder must still return false.
        let revDir = snapshots.appendingPathComponent("abc123")
        try FileManager.default.createDirectory(at: revDir, withIntermediateDirectories: true)
        #expect(EmbeddingWorker.modelIsCached("google/embeddinggemma-2", environment: env) == false)

        // Non-empty snapshot folder returns true.
        try Data("weights".utf8).write(to: revDir.appendingPathComponent("config.json"))
        #expect(EmbeddingWorker.modelIsCached("google/embeddinggemma-2", environment: env) == true)
    }

    @Test func tailOfLogBoundsReadsAndDecodesInvalidUTF8Lossily() throws {
        let logURL = folder.appendingPathComponent("big-worker.log")
        var data = Data(repeating: 0x41, count: 64 * 1024) // 64 KiB prefix
        data.append(contentsOf: [0x0A, 0xFF, 0xFE, 0x20]) // invalid UTF-8 bytes
        data.append(contentsOf: "final diagnostic line\n".utf8)
        try data.write(to: logURL)

        let tail = EmbeddingWorker.tailOfLog(logURL, maxBytes: 1024)
        #expect(tail.contains("final diagnostic line"))
    }

    // MARK: Subprocess Worker IPC & lifecycle tests (POSIX)

    #if !os(Windows)
    private func makeStubScript(named name: String, body: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(body.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func encodeFloats(_ values: [Float]) -> String {
        values.withUnsafeBufferPointer { Data(buffer: $0).base64EncodedString() }
    }

    @Test func workerHandlesCRLFBlankLinesAndAppendsToNestedLog() throws {
        var unit = [Float](repeating: 0, count: Vectors.dimension)
        unit[0] = 1.0
        let b64 = encodeFloats(unit)
        let script = try makeStubScript(named: "stub-crlf.sh", body: """
            #!/bin/sh
            echo "stderr-run" >&2
            printf '\\r\\n'
            printf '{"ready":true,"info":{"model":"test","revision":"1234567","runtime":"stub","dtype":"f32","dim":\(Vectors.dimension),"text_only":true}}\\r\\n'
            while IFS= read -r line; do
              case "$line" in
                *'"op":"quit"'*) exit 0 ;;
                *'"op":"text"'*)
                  printf '\\r\\n'
                  printf '{"id":1,"ok":true,"dim":\(Vectors.dimension),"vectors":"\(b64)","errors":[null]}\\r\\n'
                  ;;
              esac
            done
            """)
        let nestedLog = folder.appendingPathComponent("logs/nested/worker.log")
        var config = WorkerConfig(executable: script, arguments: [])
        config.log = nestedLog
        config.readTimeout = 5

        let worker1 = try EmbeddingWorker(config, textOnly: true)
        let vecs = try worker1.embedTexts(["hello"])
        #expect(vecs.count == 1)
        #expect(vecs[0].count == Vectors.dimension)
        #expect(vecs[0][0] == 1.0)
        worker1.close()

        // Second start appends instead of truncating `worker.log`.
        let worker2 = try EmbeddingWorker(config, textOnly: true)
        worker2.close()
        let logText = try String(contentsOf: nestedLog, encoding: .utf8)
        let occurrences = logText.components(separatedBy: "stderr-run").count - 1
        #expect(occurrences == 2)
    }

    @Test func workerWrapsInvalidJSONAndValidatesTextErrorsDimBytesAndFiniteness() throws {
        let validB64 = encodeFloats([Float](repeating: 0.01, count: Vectors.dimension))
        var nanVec = [Float](repeating: 0.01, count: Vectors.dimension)
        nanVec[5] = .nan
        let nanB64 = encodeFloats(nanVec)
        var extraBytesData = [Float](repeating: 0.01, count: Vectors.dimension).withUnsafeBufferPointer { Data(buffer: $0) }
        extraBytesData.append(0x7F) // 1 trailing corrupt byte
        let badBytesB64 = extraBytesData.base64EncodedString()

        func fastConfig(_ executable: URL) -> WorkerConfig {
            var config = WorkerConfig(executable: executable, arguments: [])
            config.readTimeout = 5
            return config
        }

        // 1. Non-JSON stdout line wraps in WorkerError.failed (never raw DecodingError).
        let badJSON = try makeStubScript(named: "stub-bad-json.sh", body: """
            #!/bin/sh
            printf '{"ready":true,"info":{"model":"t","revision":"1234567","runtime":"s","dtype":"f","dim":\(Vectors.dimension),"text_only":true}}\\n'
            IFS= read -r _
            printf 'stray OpenVINO log line\\n'
            exit 0
            """)
        let w1 = try EmbeddingWorker(fastConfig(badJSON), textOnly: true)
        defer { w1.close() }
        #expect(throws: WorkerError.self) { _ = try w1.embedTexts(["a"]) }

        // 2. Per-item error on embedTexts throws WorkerError instead of returning [].
        let textErr = try makeStubScript(named: "stub-text-err.sh", body: """
            #!/bin/sh
            printf '{"ready":true,"info":{"model":"t","revision":"1234567","runtime":"s","dtype":"f","dim":\(Vectors.dimension),"text_only":true}}\\n'
            IFS= read -r _
            printf '{"id":1,"ok":true,"dim":\(Vectors.dimension),"vectors":"\(validB64)","errors":["bad text"]}\\n'
            exit 0
            """)
        let w2 = try EmbeddingWorker(fastConfig(textErr), textOnly: true)
        defer { w2.close() }
        #expect(throws: WorkerError.self) { _ = try w2.embedTexts(["a"]) }

        // 3. Wrong dim rejected.
        let wrongDim = try makeStubScript(named: "stub-wrong-dim.sh", body: """
            #!/bin/sh
            printf '{"ready":true,"info":{"model":"t","revision":"1234567","runtime":"s","dtype":"f","dim":\(Vectors.dimension),"text_only":true}}\\n'
            IFS= read -r _
            printf '{"id":1,"ok":true,"dim":128,"vectors":"\(validB64)","errors":[null]}\\n'
            exit 0
            """)
        let w3 = try EmbeddingWorker(fastConfig(wrongDim), textOnly: true)
        defer { w3.close() }
        #expect(throws: WorkerError.self) { _ = try w3.embedTexts(["a"]) }

        // 4. Trailing corrupt byte rejected.
        let badBytes = try makeStubScript(named: "stub-bad-bytes.sh", body: """
            #!/bin/sh
            printf '{"ready":true,"info":{"model":"t","revision":"1234567","runtime":"s","dtype":"f","dim":\(Vectors.dimension),"text_only":true}}\\n'
            IFS= read -r _
            printf '{"id":1,"ok":true,"dim":\(Vectors.dimension),"vectors":"\(badBytesB64)","errors":[null]}\\n'
            exit 0
            """)
        let w4 = try EmbeddingWorker(fastConfig(badBytes), textOnly: true)
        defer { w4.close() }
        #expect(throws: WorkerError.self) { _ = try w4.embedTexts(["a"]) }

        // 5. Non-finite NaN float rejected.
        let nanScript = try makeStubScript(named: "stub-nan.sh", body: """
            #!/bin/sh
            printf '{"ready":true,"info":{"model":"t","revision":"1234567","runtime":"s","dtype":"f","dim":\(Vectors.dimension),"text_only":true}}\\n'
            IFS= read -r _
            printf '{"id":1,"ok":true,"dim":\(Vectors.dimension),"vectors":"\(nanB64)","errors":[null]}\\n'
            exit 0
            """)
        let w5 = try EmbeddingWorker(fastConfig(nanScript), textOnly: true)
        defer { w5.close() }
        #expect(throws: WorkerError.self) { _ = try w5.embedTexts(["a"]) }
    }

    @Test func fileFetcherAcceptsChunked206CaseInsensitiveAndRejectsHTMLCaptivePortals() {
        // RFC 9110 chunked 206 with uppercase BYTES and partial end < fileBytes - 1.
        #expect(
            FileFetcher.validateResponse(
                status: 206, expectedContentLength: 400, contentRange: "BYTES 200-599/1000",
                written: 200, fileBytes: 1000, host: "cdn.example.com",
                contentType: "application/octet-stream"
            ) == .accept(offset: 200)
        )
        // Captive portal returning 200 text/html must be rejected without deleting partial.
        let htmlDecision = FileFetcher.validateResponse(
            status: 200, expectedContentLength: -1, contentRange: nil,
            written: 500, fileBytes: 1000, host: "huggingface.co",
            contentType: "text/html; charset=utf-8"
        )
        guard case .reject(let msg, let retry, let deletePartial) = htmlDecision else {
            Issue.record("expected text/html captive portal to be rejected")
            return
        }
        #expect(retry == true)
        #expect(deletePartial == false)
        #expect(msg.contains("HTML"))

        // Error unwrapping preserves underlying domain/code.
        let underlying = NSError(domain: "NSPOSIXErrorDomain", code: 54, userInfo: [NSLocalizedDescriptionKey: "Connection reset by peer"])
        let wrapped = NSError(domain: NSURLErrorDomain, code: -1005, userInfo: [
            NSLocalizedDescriptionKey: "The network connection was lost.",
            NSUnderlyingErrorKey: underlying,
        ])
        let described = FileFetcher.describeError(wrapped)
        #expect(described.contains("Connection reset by peer"))
        #expect(described.contains("54"))
    }

    @Test func workerReadTimeoutAndTerminateActiveStopHungChild() throws {
        let hangScript = try makeStubScript(named: "stub-hang.sh", body: """
            #!/bin/sh
            printf '{"ready":true,"info":{"model":"t","revision":"1234567","runtime":"s","dtype":"f","dim":\(Vectors.dimension),"text_only":true}}\\n'
            exec sleep 15
            """)
        var config = WorkerConfig(executable: hangScript, arguments: [])
        config.startupTimeout = 5.0
        config.rpcTimeout = 0.4

        let started = Date()
        let w1 = try EmbeddingWorker(config, textOnly: true)
        defer { w1.close() }
        // Live child PID is exposed for Watchdog RSS accounting.
        #expect(!EmbeddingWorker.activeProcessIDs().isEmpty)
        #expect(throws: WorkerError.self) { _ = try w1.embedTexts(["hung"]) }
        // Force-close on timeout must NOT pay the 3s graceful quit delay.
        #expect(Date().timeIntervalSince(started) < 2.5)
        // Subsequent calls after force-close immediately throw WorkerError.died.
        #expect(throws: WorkerError.self) { _ = try w1.embedTexts(["after-timeout"]) }

        // terminateActive() kills live tracked workers cleanly.
        var config2 = WorkerConfig(executable: hangScript, arguments: [])
        config2.readTimeout = 5
        let w2 = try EmbeddingWorker(config2, textOnly: true)
        defer { w2.close() }
        EmbeddingWorker.terminateActive()
        #expect(throws: WorkerError.self) { _ = try w2.embedTexts(["after-terminate"]) }
    }

    @Test func workerPingAndStrictValidationRejectsZeroNormFloat16OverflowAndMismatchedErrors() throws {
        let zeroB64 = encodeFloats([Float](repeating: 0, count: Vectors.dimension))
        let overflowB64 = encodeFloats([Float](repeating: 100_000, count: Vectors.dimension))
        var unit = [Float](repeating: 0, count: Vectors.dimension)
        unit[0] = 1.0
        let unitB64 = encodeFloats(unit)

        let script = try makeStubScript(named: "stub-strict.sh", body: """
            #!/bin/sh
            printf '{"ready":true,"info":{"model":"t","revision":"1234567","runtime":"s","dtype":"f","dim":\(Vectors.dimension),"text_only":true}}\\n'
            while IFS= read -r line; do
              case "$line" in
                *'"op":"quit"'*) exit 0 ;;
                *'"op":"info"'*)
                  printf '{"id":1,"ok":true,"info":{"model":"t","revision":"1234567","runtime":"s","dtype":"f","dim":\(Vectors.dimension),"text_only":true}}\\n'
                  ;;
                *'"zero"'*)
                  printf '{"id":2,"ok":true,"dim":\(Vectors.dimension),"vectors":"\(zeroB64)","errors":[null]}\\n'
                  ;;
                *'"overflow"'*)
                  printf '{"id":3,"ok":true,"dim":\(Vectors.dimension),"vectors":"\(overflowB64)","errors":[null]}\\n'
                  ;;
                *'"bad-errors"'*)
                  printf '{"id":4,"ok":true,"dim":\(Vectors.dimension),"vectors":"\(unitB64)","errors":[null,null]}\\n'
                  ;;
              esac
            done
            """)
        var config = WorkerConfig(executable: script, arguments: [])
        config.readTimeout = 5
        let worker = try EmbeddingWorker(config, textOnly: true)
        defer { worker.close() }

        let pinged = try worker.ping()
        #expect(pinged.model == "t")
        #expect(throws: WorkerError.self) { _ = try worker.embedTexts(["zero"]) }
        #expect(throws: WorkerError.self) { _ = try worker.embedTexts(["overflow"]) }
        #expect(throws: WorkerError.self) { _ = try worker.embedTexts(["bad-errors"]) }
    }
    #endif
}
