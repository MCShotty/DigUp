import Foundation

/// Persists per-file click-through counts and pinned state for ranking boosts across sessions.
/// Stored as `<directory>/<filename>` (default `usage.json`) using atomic cross-platform replacement.
public final class UsageStore: @unchecked Sendable {
    public static let defaultFilename = "usage.json"
    public static let pinnedBoost: Double = 0.22
    public static let clickScale: Double = 0.06
    public static let maxClickBoost: Double = 0.18
    public static let maxTotalBoost: Double = 0.35
    public static let halfLifeDays: Double = 30.0
    public static let maxEntries: Int = 2000

    private struct Entry: Codable, Equatable {
        var count: Int
        var lastOpened: TimeInterval?
        var pinned: Bool
    }

    private struct StoreFile: Codable {
        var schemaVersion: Int
        var entries: [String: Entry]

        init(schemaVersion: Int = 1, entries: [String: Entry]) {
            self.schemaVersion = schemaVersion
            self.entries = entries
        }

        private enum CodingKeys: String, CodingKey {
            case schemaVersion
            case entries
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
            self.entries = try container.decodeIfPresent([String: Entry].self, forKey: .entries) ?? [:]
        }
    }

    private let directory: URL
    private let fileURL: URL
    private let lock = NSLock()
    private var entries: [String: Entry]

    /// Produces a cross-platform canonical key for a file path (normalized separators/trailing slashes,
    /// and case-folded on Windows).
    public static func canonicalKey(_ path: String) -> String {
        let normalized = FolderSelection.normalizedPath(path)
        #if os(Windows)
        return normalized.lowercased()
        #else
        return normalized
        #endif
    }

    /// Loads `<directory>/<filename>` if present and valid; tolerates missing or corrupt files cleanly.
    public init(directory: URL, filename: String = "usage.json") {
        self.directory = directory
        self.fileURL = directory.appendingPathComponent(filename)
        self.entries = Self.load(from: self.fileURL)
    }

    /// Records that a user opened `path`, incrementing its count, refreshing `lastOpened`, and persisting atomically.
    public func recordOpen(path: String, now: Date = Date()) {
        let key = Self.canonicalKey(path)
        guard !key.isEmpty else { return }
        lock.withLock {
            var entry = entries[key] ?? Entry(count: 0, lastOpened: nil, pinned: false)
            entry.count += 1
            entry.lastOpened = now.timeIntervalSince1970
            entries[key] = entry
            pruneIfNeededLocked()
            saveLocked()
        }
    }

    /// Marks or unmarks `path` as pinned, removing entries that have neither pin state nor open history.
    public func setPinned(path: String, pinned: Bool, now: Date = Date()) {
        _ = now
        let key = Self.canonicalKey(path)
        guard !key.isEmpty else { return }
        lock.withLock {
            var changed = false
            if pinned {
                if var existing = entries[key] {
                    if !existing.pinned {
                        existing.pinned = true
                        entries[key] = existing
                        changed = true
                    }
                } else {
                    entries[key] = Entry(count: 0, lastOpened: nil, pinned: true)
                    changed = true
                }
            } else if var existing = entries[key] {
                if existing.pinned {
                    existing.pinned = false
                    if existing.count <= 0 {
                        entries.removeValue(forKey: key)
                    } else {
                        entries[key] = existing
                    }
                    changed = true
                }
            }
            if changed {
                saveLocked()
            }
        }
    }

    /// Replaces the stored pinned set with `paths` while preserving open counts and timestamps.
    public func syncPinnedPaths(_ paths: [String], now: Date = Date()) {
        _ = now
        let newPinned = Set(paths.map(Self.canonicalKey).filter { !$0.isEmpty })
        lock.withLock {
            var changed = false
            for key in Array(entries.keys) {
                guard var entry = entries[key] else { continue }
                let shouldPin = newPinned.contains(key)
                if entry.pinned != shouldPin {
                    entry.pinned = shouldPin
                    if !entry.pinned && entry.count <= 0 {
                        entries.removeValue(forKey: key)
                    } else {
                        entries[key] = entry
                    }
                    changed = true
                }
            }
            for key in newPinned where entries[key] == nil {
                entries[key] = Entry(count: 0, lastOpened: nil, pinned: true)
                changed = true
            }
            if changed {
                saveLocked()
            }
        }
    }

    /// Computes per-path ranking boosts keyed by `canonicalKey(path)`.
    /// Pinned paths receive `+0.22`; click-through adds `min(0.18, 0.06 * log2(1 + effectiveCount))`
    /// with a 30-day half-life; total boost per path is capped at `0.35`.
    public func boosts(extraPinnedPaths: [String] = [], now: Date = Date()) -> [String: Double] {
        let extraPinned = Set(extraPinnedPaths.map(Self.canonicalKey).filter { !$0.isEmpty })
        let nowSeconds = now.timeIntervalSince1970
        return lock.withLock {
            var result: [String: Double] = [:]
            for (key, entry) in entries {
                var total = 0.0
                if entry.pinned || extraPinned.contains(key) {
                    total += Self.pinnedBoost
                }
                if entry.count > 0 {
                    let ageSeconds = max(0.0, nowSeconds - (entry.lastOpened ?? nowSeconds))
                    let ageDays = ageSeconds / 86_400.0
                    let effectiveCount = Double(entry.count) * pow(0.5, ageDays / Self.halfLifeDays)
                    let clickBoost = min(Self.maxClickBoost, Self.clickScale * log2(1.0 + effectiveCount))
                    total += clickBoost
                }
                if total > 0.0 {
                    result[key] = min(Self.maxTotalBoost, total)
                }
            }
            for key in extraPinned where result[key] == nil {
                result[key] = Self.pinnedBoost
            }
            return result
        }
    }

    private func pruneIfNeededLocked() {
        guard entries.count > Self.maxEntries else { return }
        let unpinned = entries.filter { !$0.value.pinned }
        let excess = entries.count - Self.maxEntries
        guard excess > 0, !unpinned.isEmpty else { return }
        // Evict least-recently-opened unpinned entries first; pinned entries are retained.
        let ordered = unpinned.sorted { lhs, rhs in
            let lTime = lhs.value.lastOpened ?? 0.0
            let rTime = rhs.value.lastOpened ?? 0.0
            if lTime != rTime { return lTime < rTime }
            if lhs.value.count != rhs.value.count { return lhs.value.count < rhs.value.count }
            return lhs.key < rhs.key
        }
        for (key, _) in ordered.prefix(excess) {
            entries.removeValue(forKey: key)
        }
    }

    private func saveLocked() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(StoreFile(entries: entries)) else { return }
        try? data.writeReplacing(fileURL)
    }

    private static func load(from url: URL) -> [String: Entry] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(StoreFile.self, from: data)
        else {
            return [:]
        }
        var sanitized: [String: Entry] = [:]
        for (rawKey, rawEntry) in decoded.entries {
            let key = canonicalKey(rawKey)
            guard !key.isEmpty else { continue }
            let count = max(0, rawEntry.count)
            let lastOpened: TimeInterval?
            if let ts = rawEntry.lastOpened, ts.isFinite {
                lastOpened = ts
            } else {
                lastOpened = nil
            }
            let pinned = rawEntry.pinned
            guard pinned || count > 0 else { continue }
            if var existing = sanitized[key] {
                existing.count += count
                existing.pinned = existing.pinned || pinned
                switch (existing.lastOpened, lastOpened) {
                case let (a?, b?): existing.lastOpened = max(a, b)
                case (nil, let b?): existing.lastOpened = b
                default: break
                }
                sanitized[key] = existing
            } else {
                sanitized[key] = Entry(count: count, lastOpened: lastOpened, pinned: pinned)
            }
        }
        return sanitized
    }
}
