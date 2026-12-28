import Foundation

/// A top-ranked search candidate passed to an optional `SearchReranker`.
public struct RerankCandidate: Sendable {
    public let fileID: Int64
    public let path: String
    public let kind: FileKind
    public let segmentKind: SegmentKind
    public let text: String
    public let baseScore: Double

    public init(
        fileID: Int64,
        path: String,
        kind: FileKind,
        segmentKind: SegmentKind,
        text: String,
        baseScore: Double
    ) {
        self.fileID = fileID
        self.path = path
        self.kind = kind
        self.segmentKind = segmentKind
        self.text = text
        self.baseScore = baseScore
    }
}

/// Optional second-stage reranker that re-scores top search candidates by `fileID`.
public protocol SearchReranker: Sendable {
    var maxCandidates: Int { get }
    func rerank(query: String, isCode: Bool, candidates: [RerankCandidate]) throws -> [Int64: Double]
}

extension SearchReranker {
    public var maxCandidates: Int { 30 }
}
