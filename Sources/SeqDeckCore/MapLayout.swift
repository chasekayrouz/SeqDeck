import Foundation

/// Read-only map geometry derived from the canonical feature expression.
/// Each original local segment remains separate, including origin-spanning joins.
public struct MapSegment: Sendable {
    public let featureID: String
    public let label: String
    public let type: String
    public let range: Range<Int>
    public let strand: Strand
    public let lane: Int
    public var partialLower = false
    public var partialUpper = false
    /// Position of this piece in the feature's biological order, and how pieces connect.
    public var piece = 0
    public var pieceCount = 1
    public var ordered = false
}
public struct MapLabel: Sendable {
    public let featureID: String
    public let text: String
    /// Angle in radians, measured clockwise from 12 o'clock.
    public let angle: Double
    /// Normalized vertical position in the appropriate left/right label column.
    public let y: Double
    public let right: Bool
}
public struct MoleculeMapLayout: Sendable {
    public let length: Int
    public let topology: Topology
    public let segments: [MapSegment]
    public let laneCount: Int
    public let labels: [MapLabel]
    public init(length: Int, topology: Topology, features: [SequenceFeature]) {
        self.length = length; self.topology = topology
        var lanes: [[Range<Int>]] = []
        var result: [MapSegment] = []
        for feature in features {
            let pieces = feature.location.segments.filter { $0.range.lowerBound >= 0 && $0.range.upperBound <= length && !$0.range.isEmpty }
            let ordered = feature.location.containsOrder
            for (index, segment) in pieces.enumerated() {
                let lane = lanes.firstIndex { !$0.contains(where: { $0.overlaps(segment.range) }) } ?? lanes.count
                if lane == lanes.count { lanes.append([]) }
                lanes[lane].append(segment.range)
                result.append(MapSegment(featureID: feature.id, label: feature.displayLabel, type: feature.type,
                                         range: segment.range, strand: segment.strand, lane: lane,
                                         partialLower: segment.partialLower, partialUpper: segment.partialUpper,
                                         piece: index, pieceCount: pieces.count, ordered: ordered))
            }
        }
        segments = result
        laneCount = lanes.count
        struct Pending { let id: String; let text: String; let angle: Double; let wantedY: Double; let right: Bool; let score: Int }
        var pending: [Pending] = []
        let segmentsByID = Dictionary(grouping: result, by: \.featureID)
        for feature in features {
            let spans = segmentsByID[feature.id] ?? []
            guard !spans.isEmpty else { continue }
            // Weighted angular midpoint gives a stable anchor even for compound features.
            let longest = spans.max { $0.range.count < $1.range.count }!
            let mid = Double(longest.range.lowerBound + longest.range.upperBound) / 2 / Double(max(1, length))
            let angle = 2 * Double.pi * mid
            pending.append(Pending(id: feature.id, text: feature.displayLabel, angle: angle,
                                   wantedY: 0.5 - 0.43 * cos(angle), right: sin(angle) >= 0,
                                   score: longest.range.count + (feature.type == "CDS" || feature.type == "gene" ? length : 0)))
        }
        let chosen = Array(pending.sorted { ($0.score, $0.id) > ($1.score, $1.id) }.prefix(28))
        var laidOut: [MapLabel] = []
        // Stable sweep on each side; compress when the plasmid is crowded.
        for side in [false, true] {
            let group = chosen.filter { $0.right == side }.sorted { ($0.wantedY, $0.id) < ($1.wantedY, $1.id) }
            let spacing = min(0.047, 0.88 / Double(max(1, group.count)))
            var cursor = 0.055
            var ys: [Double] = []
            for item in group { let y = max(item.wantedY, cursor); ys.append(y); cursor = y + spacing }
            if let last = ys.last, last > 0.945 { ys = ys.map { $0 - (last - 0.945) } }
            for (item, y) in zip(group, ys) {
                laidOut.append(MapLabel(featureID: item.id, text: item.text, angle: item.angle, y: y, right: side))
            }
        }
        labels = laidOut.sorted { $0.featureID < $1.featureID }
    }
}
