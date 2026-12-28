import Foundation

/// Per-query outcome emitted by `digup eval` and benchmark tests.
public struct EvalQueryOutcome: Codable, Sendable, Equatable {
    public let q: String
    public let tag: String
    public let isNegative: Bool
    public let expectedCount: Int
    public let ranks: [Int]
    public let firstRank: Int?
    public let strongCount: Int
    public let hitCount: Int
    public let topPath: String?
    public let topLoc: String?
    public let ndcg5: Double
    public let ndcg10: Double
    public let multiR5: Double
    public let multiR10: Double
    public let foldedTargets: Int
    public let latencyMs: Double

    public init(
        q: String,
        tag: String,
        isNegative: Bool,
        expectedCount: Int,
        ranks: [Int],
        firstRank: Int?,
        strongCount: Int,
        hitCount: Int,
        topPath: String?,
        topLoc: String?,
        ndcg5: Double,
        ndcg10: Double,
        multiR5: Double,
        multiR10: Double,
        foldedTargets: Int,
        latencyMs: Double
    ) {
        self.q = q
        self.tag = tag
        self.isNegative = isNegative
        self.expectedCount = expectedCount
        self.ranks = ranks
        self.firstRank = firstRank
        self.strongCount = strongCount
        self.hitCount = hitCount
        self.topPath = topPath
        self.topLoc = topLoc
        self.ndcg5 = ndcg5
        self.ndcg10 = ndcg10
        self.multiR5 = multiR5
        self.multiR10 = multiR10
        self.foldedTargets = foldedTargets
        self.latencyMs = latencyMs
    }
}

/// Aggregate ranking metrics over positive (answerable) eval queries.
public struct EvalAggregate: Codable, Sendable, Equatable {
    public let count: Int
    public let rAt1: Double
    public let rAt5: Double
    public let rAt10: Double
    public let multiRAt5: Double
    public let multiRAt10: Double
    public let mrr: Double
    public let ndcgAt5: Double
    public let ndcgAt10: Double
    public let avgShown: Double
    public let avgListed: Double
    public let primaryFoldLoss: Double
    public let targetFoldLoss: Double

    public init(
        count: Int,
        rAt1: Double,
        rAt5: Double,
        rAt10: Double,
        multiRAt5: Double,
        multiRAt10: Double,
        mrr: Double,
        ndcgAt5: Double,
        ndcgAt10: Double,
        avgShown: Double,
        avgListed: Double,
        primaryFoldLoss: Double,
        targetFoldLoss: Double
    ) {
        self.count = count
        self.rAt1 = rAt1
        self.rAt5 = rAt5
        self.rAt10 = rAt10
        self.multiRAt5 = multiRAt5
        self.multiRAt10 = multiRAt10
        self.mrr = mrr
        self.ndcgAt5 = ndcgAt5
        self.ndcgAt10 = ndcgAt10
        self.avgShown = avgShown
        self.avgListed = avgListed
        self.primaryFoldLoss = primaryFoldLoss
        self.targetFoldLoss = targetFoldLoss
    }
}

/// Aggregate rejection metrics over negative (unanswerable) eval queries.
public struct EvalNegativeAggregate: Codable, Sendable, Equatable {
    public let count: Int
    public let zeroResultAcc: Double
    public let fpr: Double
    public let strongFpr: Double
    public let avgFpHits: Double

    public init(
        count: Int,
        zeroResultAcc: Double,
        fpr: Double,
        strongFpr: Double,
        avgFpHits: Double
    ) {
        self.count = count
        self.zeroResultAcc = zeroResultAcc
        self.fpr = fpr
        self.strongFpr = strongFpr
        self.avgFpHits = avgFpHits
    }
}

/// Search and query-embedding latency statistics for an eval run (milliseconds).
public struct EvalLatencyStats: Codable, Sendable, Equatable {
    public let p50Ms: Double
    public let p95Ms: Double
    public let maxMs: Double
    public let embedTotalMs: Double
    public let embedPerQueryMs: Double

    public init(
        p50Ms: Double,
        p95Ms: Double,
        maxMs: Double,
        embedTotalMs: Double,
        embedPerQueryMs: Double
    ) {
        self.p50Ms = p50Ms
        self.p95Ms = p95Ms
        self.maxMs = maxMs
        self.embedTotalMs = embedTotalMs
        self.embedPerQueryMs = embedPerQueryMs
    }
}

/// Serializable eval report consumed by baseline comparisons and benchmark tests.
public struct EvalReport: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let timestamp: String
    public let evalFile: String
    public let depth: Int
    public let zGate: Double
    public let wordWeight: Double
    public let vectorSources: [String: String]
    public let positive: EvalAggregate
    public let negative: EvalNegativeAggregate?
    public let byTag: [String: EvalAggregate]
    public let negativeByTag: [String: EvalNegativeAggregate]
    public let latency: EvalLatencyStats
    public let queries: [EvalQueryOutcome]

    public init(
        schemaVersion: Int = 1,
        timestamp: String,
        evalFile: String,
        depth: Int,
        zGate: Double,
        wordWeight: Double,
        vectorSources: [String: String],
        positive: EvalAggregate,
        negative: EvalNegativeAggregate?,
        byTag: [String: EvalAggregate],
        negativeByTag: [String: EvalNegativeAggregate],
        latency: EvalLatencyStats,
        queries: [EvalQueryOutcome]
    ) {
        self.schemaVersion = schemaVersion
        self.timestamp = timestamp
        self.evalFile = evalFile
        self.depth = depth
        self.zGate = zGate
        self.wordWeight = wordWeight
        self.vectorSources = vectorSources
        self.positive = positive
        self.negative = negative
        self.byTag = byTag
        self.negativeByTag = negativeByTag
        self.latency = latency
        self.queries = queries
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case timestamp
        case evalFile
        case depth
        case zGate
        case wordWeight
        case vectorSources
        case positive
        case negative
        case byTag
        case negativeByTag
        case latency
        case queries
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.timestamp = try container.decode(String.self, forKey: .timestamp)
        self.evalFile = try container.decode(String.self, forKey: .evalFile)
        self.depth = try container.decode(Int.self, forKey: .depth)
        self.zGate = try container.decode(Double.self, forKey: .zGate)
        self.wordWeight = try container.decode(Double.self, forKey: .wordWeight)
        self.vectorSources = try container.decode([String: String].self, forKey: .vectorSources)
        self.positive = try container.decode(EvalAggregate.self, forKey: .positive)
        self.negative = try container.decodeIfPresent(EvalNegativeAggregate.self, forKey: .negative)
        self.byTag = try container.decode([String: EvalAggregate].self, forKey: .byTag)
        self.negativeByTag = try container.decode([String: EvalNegativeAggregate].self, forKey: .negativeByTag)
        self.latency = try container.decode(EvalLatencyStats.self, forKey: .latency)
        self.queries = try container.decode([EvalQueryOutcome].self, forKey: .queries)
    }
}

/// Comparison result between a baseline `EvalReport` and a current `EvalReport`.
public struct EvalDiff: Codable, Sendable, Equatable {
    public struct MetricDelta: Codable, Sendable, Equatable {
        public let name: String
        public let baseline: Double
        public let current: Double
        public let delta: Double
        public let lowerIsBetter: Bool
        public let isRegression: Bool
        public let isImprovement: Bool

        public init(
            name: String,
            baseline: Double,
            current: Double,
            delta: Double,
            lowerIsBetter: Bool,
            isRegression: Bool,
            isImprovement: Bool
        ) {
            self.name = name
            self.baseline = baseline
            self.current = current
            self.delta = delta
            self.lowerIsBetter = lowerIsBetter
            self.isRegression = isRegression
            self.isImprovement = isImprovement
        }
    }

    public struct TagDelta: Codable, Sendable, Equatable {
        public let tag: String
        public let isNegative: Bool
        public let baselineCount: Int
        public let currentCount: Int
        public let metrics: [MetricDelta]

        public init(
            tag: String,
            isNegative: Bool,
            baselineCount: Int,
            currentCount: Int,
            metrics: [MetricDelta]
        ) {
            self.tag = tag
            self.isNegative = isNegative
            self.baselineCount = baselineCount
            self.currentCount = currentCount
            self.metrics = metrics
        }
    }

    public struct QueryDelta: Codable, Sendable, Equatable {
        public let q: String
        public let tag: String
        public let isNegative: Bool
        public let baselineRank: Int?
        public let currentRank: Int?
        public let baselineHitCount: Int
        public let currentHitCount: Int
        public let ndcg10Delta: Double
        public let isRegression: Bool
        public let isImprovement: Bool

        public init(
            q: String,
            tag: String,
            isNegative: Bool,
            baselineRank: Int?,
            currentRank: Int?,
            baselineHitCount: Int,
            currentHitCount: Int,
            ndcg10Delta: Double,
            isRegression: Bool,
            isImprovement: Bool
        ) {
            self.q = q
            self.tag = tag
            self.isNegative = isNegative
            self.baselineRank = baselineRank
            self.currentRank = currentRank
            self.baselineHitCount = baselineHitCount
            self.currentHitCount = currentHitCount
            self.ndcg10Delta = ndcg10Delta
            self.isRegression = isRegression
            self.isImprovement = isImprovement
        }
    }

    public let maxDrop: Double
    public let warnings: [String]
    public let overall: [MetricDelta]
    public let negativeOverall: [MetricDelta]
    public let byTag: [TagDelta]
    public let regressedQueries: [QueryDelta]
    public let improvedQueries: [QueryDelta]
    public let hasRegression: Bool

    public init(
        maxDrop: Double,
        warnings: [String],
        overall: [MetricDelta],
        negativeOverall: [MetricDelta],
        byTag: [TagDelta],
        regressedQueries: [QueryDelta],
        improvedQueries: [QueryDelta],
        hasRegression: Bool
    ) {
        self.maxDrop = maxDrop
        self.warnings = warnings
        self.overall = overall
        self.negativeOverall = negativeOverall
        self.byTag = byTag
        self.regressedQueries = regressedQueries
        self.improvedQueries = improvedQueries
        self.hasRegression = hasRegression
    }

    /// Formats a clean human-readable diff table for CLI output and CI logs.
    public func formatSummary() -> String {
        var lines: [String] = []

        if !warnings.isEmpty {
            lines.append("Warnings:")
            for warning in warnings {
                lines.append("  ! \(warning)")
            }
            lines.append("")
        }

        func padRight(_ s: String, _ width: Int) -> String {
            if s.count >= width { return s }
            return s + String(repeating: " ", count: width - s.count)
        }

        func padLeft(_ s: String, _ width: Int) -> String {
            if s.count >= width { return s }
            return String(repeating: " ", count: width - s.count) + s
        }

        func fmtMetric(_ m: MetricDelta, nameWidth: Int = 18) -> String {
            let marker: String
            if m.isRegression {
                marker = "REGR"
            } else if m.isImprovement {
                marker = "+"
            } else {
                marker = "="
            }
            let sign = m.delta >= 0 ? "+" : ""
            return "  \(padRight(m.name, nameWidth)) "
                + "\(padLeft(String(format: "%.4f", m.baseline), 7)) -> "
                + "\(padLeft(String(format: "%.4f", m.current), 7))  "
                + "(\(padLeft("\(sign)\(String(format: "%.4f", m.delta))", 8)))  "
                + "\(marker)\(m.lowerIsBetter ? " (lower better)" : "")"
        }

        if !overall.isEmpty {
            lines.append("Overall (positive):")
            lines.append("  \(padRight("metric", 18)) \(padLeft("base", 7))    \(padLeft("curr", 7))  \(padLeft("delta", 10))  status")
            for m in overall {
                lines.append(fmtMetric(m))
            }
        }

        if !negativeOverall.isEmpty {
            lines.append("")
            lines.append("Overall (negative):")
            lines.append("  \(padRight("metric", 18)) \(padLeft("base", 7))    \(padLeft("curr", 7))  \(padLeft("delta", 10))  status")
            for m in negativeOverall {
                lines.append(fmtMetric(m))
            }
        }

        if !byTag.isEmpty {
            lines.append("")
            lines.append("By tag:")
            for td in byTag {
                let kind = td.isNegative ? "neg" : "pos"
                let countNote = td.baselineCount == td.currentCount
                    ? "n=\(td.currentCount)"
                    : "n=\(td.baselineCount)->\(td.currentCount)"
                lines.append("  [\(td.tag)] (\(kind), \(countNote))")
                for m in td.metrics {
                    lines.append("  " + fmtMetric(m, nameWidth: 16))
                }
            }
        }

        func formatRank(_ r: Int?) -> String { r.map { "#\($0)" } ?? "miss" }

        if !regressedQueries.isEmpty {
            lines.append("")
            lines.append("Regressed queries (\(regressedQueries.count)):")
            for qd in regressedQueries.prefix(20) {
                if qd.isNegative {
                    lines.append("  - [\(qd.tag)] \"\(qd.q)\"  fp hits: \(qd.baselineHitCount) -> \(qd.currentHitCount)")
                } else {
                    lines.append("  - [\(qd.tag)] \"\(qd.q)\"  rank: \(formatRank(qd.baselineRank)) -> \(formatRank(qd.currentRank))  (ndcg@10 \(String(format: "%+.4f", qd.ndcg10Delta)))")
                }
            }
            if regressedQueries.count > 20 {
                lines.append("  ... and \(regressedQueries.count - 20) more")
            }
        }

        if !improvedQueries.isEmpty {
            lines.append("")
            lines.append("Improved queries (\(improvedQueries.count)):")
            for qd in improvedQueries.prefix(20) {
                if qd.isNegative {
                    lines.append("  + [\(qd.tag)] \"\(qd.q)\"  fp hits: \(qd.baselineHitCount) -> \(qd.currentHitCount)")
                } else {
                    lines.append("  + [\(qd.tag)] \"\(qd.q)\"  rank: \(formatRank(qd.baselineRank)) -> \(formatRank(qd.currentRank))  (ndcg@10 \(String(format: "%+.4f", qd.ndcg10Delta)))")
                }
            }
            if improvedQueries.count > 20 {
                lines.append("  ... and \(improvedQueries.count - 20) more")
            }
        }

        lines.append("")
        let verdict = hasRegression ? "FAIL: regression detected" : "PASS: no regressions"
        lines.append("\(verdict) (maxDrop=\(String(format: "%.4f", maxDrop)))")
        return lines.joined(separator: "\n")
    }
}

/// Ranking evaluation math, report aggregation, and baseline diffing.
public enum EvalMetrics {
    private static let epsilon = 1e-12

    /// Binary-gain nDCG@k with deduplicated 1-based matched ranks and IDCG over `min(k, expectedCount)`.
    public static func ndcg(matchedRanks: [Int], expectedCount: Int, k: Int) -> Double {
        guard k > 0, expectedCount > 0 else { return 0.0 }
        let distinct = Set(matchedRanks.filter { $0 >= 1 && $0 <= k })
        guard !distinct.isEmpty else { return 0.0 }
        let dcg = distinct.reduce(0.0) { $0 + 1.0 / log2(Double($1 + 1)) }
        let idealCount = min(k, expectedCount)
        let idcg = (1...idealCount).reduce(0.0) { $0 + 1.0 / log2(Double($1 + 1)) }
        guard idcg > 0.0 else { return 0.0 }
        return dcg / idcg
    }

    /// Fraction of expected targets found at distinct 1-based ranks within `1...k`.
    public static func multiRecall(matchedRanks: [Int], expectedCount: Int, k: Int) -> Double {
        guard k > 0, expectedCount > 0 else { return 0.0 }
        let distinct = Set(matchedRanks.filter { $0 >= 1 && $0 <= k })
        return min(1.0, Double(distinct.count) / Double(expectedCount))
    }

    /// Linearly interpolated percentile over a pre-sorted array, with `p` in `0.0...1.0`.
    public static func percentile(_ sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0.0 }
        let clampedP = min(1.0, max(0.0, p))
        let position = clampedP * Double(sorted.count - 1)
        let lower = Int(position)
        let upper = min(lower + 1, sorted.count - 1)
        let fraction = position - Double(lower)
        return sorted[lower] * (1.0 - fraction) + sorted[upper] * fraction
    }

    /// Aggregates per-query outcomes into a complete `EvalReport`.
    public static func evaluateOutcomes(
        _ outcomes: [EvalQueryOutcome],
        evalFile: String,
        depth: Int,
        zGate: Double,
        wordWeight: Double,
        vectorSources: [String: String],
        embedTotalMs: Double,
        timestamp: String? = nil
    ) -> EvalReport {
        let positives = outcomes.filter { !$0.isNegative }
        let negatives = outcomes.filter { $0.isNegative }

        let positiveAgg = aggregatePositive(positives)
        let negativeAgg: EvalNegativeAggregate? = negatives.isEmpty ? nil : aggregateNegative(negatives)

        let byTag = Dictionary(grouping: positives, by: \.tag).mapValues(aggregatePositive)
        let negativeByTag = Dictionary(grouping: negatives, by: \.tag).mapValues(aggregateNegative)

        let sortedLatencies = outcomes.map(\.latencyMs).sorted()
        let embedPerQueryMs = outcomes.isEmpty ? 0.0 : embedTotalMs / Double(outcomes.count)
        let latency = EvalLatencyStats(
            p50Ms: percentile(sortedLatencies, p: 0.50),
            p95Ms: percentile(sortedLatencies, p: 0.95),
            maxMs: sortedLatencies.last ?? 0.0,
            embedTotalMs: embedTotalMs,
            embedPerQueryMs: embedPerQueryMs
        )

        let resolvedTimestamp: String
        if let timestamp {
            resolvedTimestamp = timestamp
        } else {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            resolvedTimestamp = formatter.string(from: Date())
        }

        return EvalReport(
            schemaVersion: 1,
            timestamp: resolvedTimestamp,
            evalFile: evalFile,
            depth: depth,
            zGate: zGate,
            wordWeight: wordWeight,
            vectorSources: vectorSources,
            positive: positiveAgg,
            negative: negativeAgg,
            byTag: byTag,
            negativeByTag: negativeByTag,
            latency: latency,
            queries: outcomes
        )
    }

    /// Compares a current `EvalReport` against a baseline, flagging regressions beyond `maxDrop`.
    public static func compare(
        baseline: EvalReport,
        current: EvalReport,
        maxDrop: Double = 0.0
    ) -> EvalDiff {
        let tol = max(0.0, maxDrop)
        var warnings: [String] = []

        if baseline.depth != current.depth {
            warnings.append("depth mismatch: baseline=\(baseline.depth) current=\(current.depth)")
        }
        if abs(baseline.zGate - current.zGate) > 1e-9 {
            warnings.append("zGate mismatch: baseline=\(baseline.zGate) current=\(current.zGate)")
        }
        if abs(baseline.wordWeight - current.wordWeight) > 1e-9 {
            warnings.append("wordWeight mismatch: baseline=\(baseline.wordWeight) current=\(current.wordWeight)")
        }
        if baseline.vectorSources != current.vectorSources {
            warnings.append("vectorSources mismatch: baseline=\(baseline.vectorSources) current=\(current.vectorSources)")
        }
        if (baseline.negative == nil) != (current.negative == nil) {
            warnings.append("negative query presence differs: baseline=\(baseline.negative?.count ?? 0) current=\(current.negative?.count ?? 0)")
        }

        func makeDelta(name: String, base: Double, curr: Double, lowerIsBetter: Bool = false) -> EvalDiff.MetricDelta {
            let delta = curr - base
            let adverseDelta = lowerIsBetter ? (curr - base) : (base - curr)
            let isRegression = adverseDelta > tol + epsilon
            let isImprovement = adverseDelta < -epsilon
            return EvalDiff.MetricDelta(
                name: name,
                baseline: base,
                current: curr,
                delta: delta,
                lowerIsBetter: lowerIsBetter,
                isRegression: isRegression,
                isImprovement: isImprovement
            )
        }

        func positiveDeltas(base: EvalAggregate, curr: EvalAggregate) -> [EvalDiff.MetricDelta] {
            [
                makeDelta(name: "rAt1", base: base.rAt1, curr: curr.rAt1),
                makeDelta(name: "rAt5", base: base.rAt5, curr: curr.rAt5),
                makeDelta(name: "rAt10", base: base.rAt10, curr: curr.rAt10),
                makeDelta(name: "multiRAt5", base: base.multiRAt5, curr: curr.multiRAt5),
                makeDelta(name: "multiRAt10", base: base.multiRAt10, curr: curr.multiRAt10),
                makeDelta(name: "mrr", base: base.mrr, curr: curr.mrr),
                makeDelta(name: "ndcgAt5", base: base.ndcgAt5, curr: curr.ndcgAt5),
                makeDelta(name: "ndcgAt10", base: base.ndcgAt10, curr: curr.ndcgAt10),
                makeDelta(name: "primaryFoldLoss", base: base.primaryFoldLoss, curr: curr.primaryFoldLoss, lowerIsBetter: true),
                makeDelta(name: "targetFoldLoss", base: base.targetFoldLoss, curr: curr.targetFoldLoss, lowerIsBetter: true),
            ]
        }

        func negativeDeltas(base: EvalNegativeAggregate, curr: EvalNegativeAggregate) -> [EvalDiff.MetricDelta] {
            [
                makeDelta(name: "zeroResultAcc", base: base.zeroResultAcc, curr: curr.zeroResultAcc),
                makeDelta(name: "fpr", base: base.fpr, curr: curr.fpr, lowerIsBetter: true),
                makeDelta(name: "strongFpr", base: base.strongFpr, curr: curr.strongFpr, lowerIsBetter: true),
                makeDelta(name: "avgFpHits", base: base.avgFpHits, curr: curr.avgFpHits, lowerIsBetter: true),
            ]
        }

        let overall = positiveDeltas(base: baseline.positive, curr: current.positive)
        let negativeOverall: [EvalDiff.MetricDelta]
        if let baseNeg = baseline.negative, let currNeg = current.negative {
            negativeOverall = negativeDeltas(base: baseNeg, curr: currNeg)
        } else {
            negativeOverall = []
        }

        let coreMetricNames: Set<String> = [
            "rAt1", "rAt5", "rAt10", "mrr", "ndcgAt5", "ndcgAt10", "primaryFoldLoss",
        ]
        var hasRegression = overall.contains { coreMetricNames.contains($0.name) && $0.isRegression }
        if let fprDelta = negativeOverall.first(where: { $0.name == "fpr" }), fprDelta.isRegression {
            hasRegression = true
        }

        var tagDeltas: [EvalDiff.TagDelta] = []
        let allPositiveTags = Set(baseline.byTag.keys).union(current.byTag.keys).sorted()
        for tag in allPositiveTags {
            guard let baseAgg = baseline.byTag[tag], let currAgg = current.byTag[tag] else {
                warnings.append("positive tag '\(tag)' only present in \(baseline.byTag[tag] == nil ? "current" : "baseline")")
                continue
            }
            tagDeltas.append(EvalDiff.TagDelta(
                tag: tag,
                isNegative: false,
                baselineCount: baseAgg.count,
                currentCount: currAgg.count,
                metrics: [
                    makeDelta(name: "rAt1", base: baseAgg.rAt1, curr: currAgg.rAt1),
                    makeDelta(name: "rAt5", base: baseAgg.rAt5, curr: currAgg.rAt5),
                    makeDelta(name: "rAt10", base: baseAgg.rAt10, curr: currAgg.rAt10),
                    makeDelta(name: "multiRAt5", base: baseAgg.multiRAt5, curr: currAgg.multiRAt5),
                    makeDelta(name: "multiRAt10", base: baseAgg.multiRAt10, curr: currAgg.multiRAt10),
                    makeDelta(name: "mrr", base: baseAgg.mrr, curr: currAgg.mrr),
                    makeDelta(name: "ndcgAt5", base: baseAgg.ndcgAt5, curr: currAgg.ndcgAt5),
                    makeDelta(name: "ndcgAt10", base: baseAgg.ndcgAt10, curr: currAgg.ndcgAt10),
                    makeDelta(name: "primaryFoldLoss", base: baseAgg.primaryFoldLoss, curr: currAgg.primaryFoldLoss, lowerIsBetter: true),
                ]
            ))
        }

        let allNegativeTags = Set(baseline.negativeByTag.keys).union(current.negativeByTag.keys).sorted()
        for tag in allNegativeTags {
            guard let baseAgg = baseline.negativeByTag[tag], let currAgg = current.negativeByTag[tag] else {
                warnings.append("negative tag '\(tag)' only present in \(baseline.negativeByTag[tag] == nil ? "current" : "baseline")")
                continue
            }
            tagDeltas.append(EvalDiff.TagDelta(
                tag: tag,
                isNegative: true,
                baselineCount: baseAgg.count,
                currentCount: currAgg.count,
                metrics: negativeDeltas(base: baseAgg, curr: currAgg)
            ))
        }

        let baseKeyed = indexQueries(baseline.queries)
        let currKeyed = indexQueries(current.queries)
        let baseKeys = Set(baseKeyed.keys)
        let currKeys = Set(currKeyed.keys)

        let removedKeys = baseKeys.subtracting(currKeys)
        let addedKeys = currKeys.subtracting(baseKeys)
        if !removedKeys.isEmpty || !addedKeys.isEmpty {
            warnings.append("query set mismatch: \(removedKeys.count) removed, \(addedKeys.count) added")
        }

        var regressedQueries: [EvalDiff.QueryDelta] = []
        var improvedQueries: [EvalDiff.QueryDelta] = []

        for key in baseKeys.intersection(currKeys).sorted() {
            guard let b = baseKeyed[key], let c = currKeyed[key] else { continue }
            let ndcg10Delta = c.ndcg10 - b.ndcg10
            let isRegression: Bool
            let isImprovement: Bool

            if b.isNegative {
                isRegression = c.hitCount > b.hitCount
                isImprovement = c.hitCount < b.hitCount
            } else {
                let rankWorsened: Bool
                let rankImproved: Bool
                switch (b.firstRank, c.firstRank) {
                case let (br?, cr?):
                    rankWorsened = cr > br
                    rankImproved = cr < br
                case (_?, nil):
                    rankWorsened = true
                    rankImproved = false
                case (nil, _?):
                    rankWorsened = false
                    rankImproved = true
                case (nil, nil):
                    rankWorsened = false
                    rankImproved = false
                }
                isRegression = rankWorsened || ndcg10Delta < -epsilon
                isImprovement = !isRegression && (rankImproved || ndcg10Delta > epsilon)
            }

            let delta = EvalDiff.QueryDelta(
                q: b.q,
                tag: b.tag,
                isNegative: b.isNegative,
                baselineRank: b.firstRank,
                currentRank: c.firstRank,
                baselineHitCount: b.hitCount,
                currentHitCount: c.hitCount,
                ndcg10Delta: ndcg10Delta,
                isRegression: isRegression,
                isImprovement: isImprovement
            )
            if isRegression {
                regressedQueries.append(delta)
            } else if isImprovement {
                improvedQueries.append(delta)
            }
        }

        regressedQueries.sort { lhs, rhs in
            if lhs.isNegative != rhs.isNegative { return !lhs.isNegative }
            if abs(lhs.ndcg10Delta - rhs.ndcg10Delta) > epsilon {
                return lhs.ndcg10Delta < rhs.ndcg10Delta
            }
            if lhs.isNegative {
                return (lhs.currentHitCount - lhs.baselineHitCount) > (rhs.currentHitCount - rhs.baselineHitCount)
            }
            return (lhs.tag, lhs.q) < (rhs.tag, rhs.q)
        }

        improvedQueries.sort { lhs, rhs in
            if lhs.isNegative != rhs.isNegative { return !lhs.isNegative }
            if abs(lhs.ndcg10Delta - rhs.ndcg10Delta) > epsilon {
                return lhs.ndcg10Delta > rhs.ndcg10Delta
            }
            if lhs.isNegative {
                return (lhs.baselineHitCount - lhs.currentHitCount) > (rhs.baselineHitCount - rhs.currentHitCount)
            }
            return (lhs.tag, lhs.q) < (rhs.tag, rhs.q)
        }

        return EvalDiff(
            maxDrop: tol,
            warnings: warnings,
            overall: overall,
            negativeOverall: negativeOverall,
            byTag: tagDeltas,
            regressedQueries: regressedQueries,
            improvedQueries: improvedQueries,
            hasRegression: hasRegression
        )
    }

    private struct QueryKey: Hashable, Comparable {
        let q: String
        let tag: String
        let isNegative: Bool
        let occurrence: Int

        static func < (lhs: QueryKey, rhs: QueryKey) -> Bool {
            if lhs.tag != rhs.tag { return lhs.tag < rhs.tag }
            if lhs.q != rhs.q { return lhs.q < rhs.q }
            if lhs.isNegative != rhs.isNegative { return !lhs.isNegative }
            return lhs.occurrence < rhs.occurrence
        }
    }

    private static func indexQueries(_ queries: [EvalQueryOutcome]) -> [QueryKey: EvalQueryOutcome] {
        var counts: [String: Int] = [:]
        var result: [QueryKey: EvalQueryOutcome] = [:]
        for query in queries {
            let base = "\(query.tag)\u{0}\(query.isNegative ? "1" : "0")\u{0}\(query.q)"
            let occurrence = counts[base, default: 0]
            counts[base] = occurrence + 1
            result[QueryKey(q: query.q, tag: query.tag, isNegative: query.isNegative, occurrence: occurrence)] = query
        }
        return result
    }

    private static func aggregatePositive(_ items: [EvalQueryOutcome]) -> EvalAggregate {
        guard !items.isEmpty else {
            return EvalAggregate(
                count: 0,
                rAt1: 0.0,
                rAt5: 0.0,
                rAt10: 0.0,
                multiRAt5: 0.0,
                multiRAt10: 0.0,
                mrr: 0.0,
                ndcgAt5: 0.0,
                ndcgAt10: 0.0,
                avgShown: 0.0,
                avgListed: 0.0,
                primaryFoldLoss: 0.0,
                targetFoldLoss: 0.0
            )
        }
        let n = Double(items.count)
        var hitAt1 = 0
        var hitAt5 = 0
        var hitAt10 = 0
        var sumMultiR5 = 0.0
        var sumMultiR10 = 0.0
        var sumMRR = 0.0
        var sumNDCG5 = 0.0
        var sumNDCG10 = 0.0
        var sumShown = 0
        var sumListed = 0
        var primaryFolded = 0
        var totalFoldedTargets = 0
        var totalExpectedTargets = 0

        for item in items {
            if let r = item.firstRank, r >= 1 {
                if r <= 1 { hitAt1 += 1 }
                if r <= 5 { hitAt5 += 1 }
                if r <= 10 { hitAt10 += 1 }
                sumMRR += 1.0 / Double(r)
                if r > item.strongCount { primaryFolded += 1 }
            }
            sumMultiR5 += item.multiR5
            sumMultiR10 += item.multiR10
            sumNDCG5 += item.ndcg5
            sumNDCG10 += item.ndcg10
            sumShown += item.strongCount
            sumListed += item.hitCount
            totalFoldedTargets += item.foldedTargets
            totalExpectedTargets += max(0, item.expectedCount)
        }

        let targetFoldLoss = totalExpectedTargets > 0
            ? Double(totalFoldedTargets) / Double(totalExpectedTargets)
            : 0.0

        return EvalAggregate(
            count: items.count,
            rAt1: Double(hitAt1) / n,
            rAt5: Double(hitAt5) / n,
            rAt10: Double(hitAt10) / n,
            multiRAt5: sumMultiR5 / n,
            multiRAt10: sumMultiR10 / n,
            mrr: sumMRR / n,
            ndcgAt5: sumNDCG5 / n,
            ndcgAt10: sumNDCG10 / n,
            avgShown: Double(sumShown) / n,
            avgListed: Double(sumListed) / n,
            primaryFoldLoss: Double(primaryFolded) / n,
            targetFoldLoss: targetFoldLoss
        )
    }

    private static func aggregateNegative(_ items: [EvalQueryOutcome]) -> EvalNegativeAggregate {
        guard !items.isEmpty else {
            return EvalNegativeAggregate(
                count: 0,
                zeroResultAcc: 0.0,
                fpr: 0.0,
                strongFpr: 0.0,
                avgFpHits: 0.0
            )
        }
        let n = Double(items.count)
        var zeroCount = 0
        var fpCount = 0
        var strongFpCount = 0
        var sumFpHits = 0

        for item in items {
            if item.hitCount == 0 {
                zeroCount += 1
            } else {
                fpCount += 1
                sumFpHits += item.hitCount
            }
            if item.strongCount > 0 {
                strongFpCount += 1
            }
        }

        return EvalNegativeAggregate(
            count: items.count,
            zeroResultAcc: Double(zeroCount) / n,
            fpr: Double(fpCount) / n,
            strongFpr: Double(strongFpCount) / n,
            avgFpHits: Double(sumFpHits) / n
        )
    }
}
