import Foundation
import CryptoKit
import CEdlib

public enum ComparisonIntent: String, CaseIterable, Sendable { case whole = "Whole sequence", partial = "Partial read" }
public enum QueryOrientation: String, Sendable { case forward = "Forward", reverse = "Reverse complement" }
public enum DifferenceKind: String, Sendable { case substitution = "Substitution", insertion = "Insertion", deletion = "Deletion", ambiguous = "Ambiguous" }

/// Immutable analysis input; never inserted into Repository by comparison.
public struct ComparisonInput: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let bases: String
    public let topology: Topology
    public let source: String
    public let sourceSHA256: String
    public let sha256: String
    public init(id: String = UUID().uuidString, name: String, bases: String, topology: Topology = .unknown,
                source: String = "Synthetic", sourceSHA256: String? = nil) {
        self.id = id; self.name = name; self.bases = bases; self.topology = topology; self.source = source
        sha256 = Self.checksum(Data(bases.utf8)); self.sourceSHA256 = sourceSHA256 ?? sha256
    }
    public init(record: DNARecord) {
        self.init(id: record.id, name: record.summary.name, bases: record.bases, topology: record.topology,
                  source: "SeqDeck record · \(record.id)")
    }
    public static func checksum(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    public static func load(urls: [URL]) throws -> [ComparisonInput] {
        var inputs = [ComparisonInput]()
        for url in urls {
            try Task.checkCancellation()
            guard url.isFileURL else { throw SeqDeckError.message("Choose a file on this Mac.") }
            let data = try Data(contentsOf: url)
            guard data.count <= 20_000_000, !data.contains(0), let text = String(data: data, encoding: .utf8) else {
                throw SeqDeckError.message("\(url.lastPathComponent): expected UTF-8 FASTA/GenBank (maximum 20 MB).")
            }
            let sequences: [ImportedSequence]
            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("LOCUS ") { sequences = try GenBank.parse(text) }
            else { sequences = try FASTA.parse(text).map { ImportedSequence(name: $0.name, header: $0.header, bases: $0.bases, topology: .unknown, metadata: nil, features: []) } }
            let checksum = Self.checksum(data)
            for (ordinal, sequence) in sequences.enumerated() {
                inputs.append(Self(name: sequence.name, bases: sequence.bases, topology: sequence.topology,
                    source: "\(url.lastPathComponent) · record \(ordinal + 1)", sourceSHA256: checksum))
            }
        }
        guard inputs.count <= 32 else { throw SeqDeckError.message("Compare at most 32 sequences in one session.") }
        return inputs
    }
}

/// Positions are zero-based original input positions, never rotated query coordinates.
/// referenceBoundary is the bond BEFORE this column: 0...N on linear, 0..<N circular.
public struct AlignmentColumn: Sendable, Equatable {
    public let referencePosition: Int?
    public let queryPosition: Int?
    public let referenceBoundary: Int
    public let referenceBase: UInt8?
    public let queryBase: UInt8? // oriented to reference; original position retained above
    public var kind: DifferenceKind? {
        guard let r = referenceBase else { return .insertion }
        guard let q = queryBase else { return .deletion }
        if ![65,67,71,84].contains(r) || ![65,67,71,84].contains(q) { return .ambiguous }
        return r == q ? nil : .substitution
    }
}
public struct ComparisonDifference: Identifiable, Sendable {
    public let id: Int // first alignment column
    public let kind: DifferenceKind
    public let columns: Range<Int>
    public var affectedBases: Int { columns.count }
}
public struct SequenceComparison: Identifiable, Sendable {
    public let analysisID = UUID() // each run has distinct rendering identity, even with reused query IDs
    public var id: String { query.id }
    public let reference: ComparisonInput
    public let query: ComparisonInput
    public let intent: ComparisonIntent
    public let orientation: QueryOrientation
    public let columns: [AlignmentColumn]
    public let differences: [ComparisonDifference]
    /// Unit edits in the displayed affine path; not necessarily minimum Levenshtein distance.
    public let editDistance: Int?
    public let alignmentCost: Int?
    public let alternativePlacements: Int
    public let placementSearchLimited: Bool
    public let warning: String?
    public var placed: Bool { !columns.isEmpty }
    public var coveredBases: Int { columns.reduce(0) { $0 + ($1.referencePosition == nil ? 0 : 1) } }
    public var exactBases: Int { columns.reduce(0) { $0 + ($1.kind == nil ? 1 : 0) } }
    public var pairedBases: Int { columns.reduce(0) { $0 + ($1.referencePosition != nil && $1.queryPosition != nil ? 1 : 0) } }
    public var unalignedQueryBases: Int { query.bases.utf8.count - columns.reduce(0) { $0 + ($1.queryPosition == nil ? 0 : 1) } }
    public var completeExactAgreement: Bool {
        placed && intent == .whole && coveredBases == reference.bases.utf8.count && differences.isEmpty && alternativePlacements == 0 && !placementSearchLimited
    }
    public func copiedBases(columns range: Range<Int>, query: Bool, originalQueryOrientation: Bool = false) -> String {
        let values = columns[range.clamped(to: columns.indices)].compactMap { query ? $0.queryBase : $0.referenceBase }
        let text = String(decoding: values, as: UTF8.self)
        return query && originalQueryOrientation && orientation == .reverse ? ComparisonEngine.reverseComplement(text) : text
    }
}

public enum ComparisonEngine {
    public static func reverseComplement(_ sequence: String) -> String {
        let from = Array("ACGTRYSWKMBDHVN".utf8), to = Array("TGCAYRSWMKVHDBN".utf8)
        let table = Dictionary(uniqueKeysWithValues: zip(from,to))
        return String(decoding: sequence.utf8.reversed().map { table[$0] ?? $0 }, as: UTF8.self)
    }
    private struct Native {
        let distance: Int
        let locations: [(Int, Int)] // inclusive target endpoints
    }
    private static func align(_ query: [UInt8], _ target: [UInt8], mode: EdlibAlignMode,
                              task: EdlibAlignTask, limit: Int) throws -> Native {
        try Task.checkCancellation()
        let result = query.withUnsafeBytes { q in target.withUnsafeBytes { r in
            edlibAlign(q.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(query.count),
                       r.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(target.count),
                       edlibNewAlignConfig(Int32(limit), mode, task, nil, 0))
        } }
        defer { edlibFreeAlignResult(result) }
        try Task.checkCancellation()
        guard result.status == EDLIB_STATUS_OK else { throw SeqDeckError.message("Alignment engine failed.") }
        var locations = [(Int,Int)]()
        if let starts = result.startLocations, let ends = result.endLocations {
            locations = (0..<Int(result.numLocations)).map { (Int(starts[$0]),Int(ends[$0])) }
        }
        return Native(distance: Int(result.editDistance), locations: locations)
    }
    private struct Candidate {
        let start: Int, length: Int, reverse: Bool, distance: Int
    }
    /// Independent of the infix optimum: exact short anchors near either query end
    /// suggest rotations even when terminal gaps make the best infix span > one lap.
    /// Each anchor proposes an interval because preceding query/reference gaps shift
    /// the true rotation by at most their edit cost.
    private static func circularAnchorCenters(reference: [UInt8], query: [UInt8], budget: Int) -> [Int] {
        let n = reference.count, k = 12
        guard n >= k, query.count >= k else { return [] }
        func key(_ bases: [UInt8], _ start: Int, circular: Bool) -> UInt64? {
            var value: UInt64 = 0
            for offset in 0..<k {
                let base = bases[circular ? (start + offset) % bases.count : start + offset]
                let digit: UInt64
                switch base { case 65: digit = 0; case 67: digit = 1; case 71: digit = 2; case 84: digit = 3; default: return nil }
                value = (value << 2) | digit
            }
            return value
        }
        var index = [UInt64: [Int]]()
        for position in 0..<n {
            if let code = key(reference, position, circular: true) { index[code, default: []].append(position) }
        }
        let windows = query.count - k + 1
        let edge = min(windows, min(256, max(64, budget * 2 + 32)))
        var options = [(position: Int, matches: [Int])]()
        var seen = Set<Int>()
        for p in Array(0..<edge) + Array(max(0, windows - edge)..<windows) where seen.insert(p).inserted {
            guard let code = key(query, p, circular: false), let matches = index[code], matches.count <= 4 else { continue }
            options.append((p, matches))
        }
        options.sort {
            if $0.matches.count != $1.matches.count { return $0.matches.count < $1.matches.count }
            let a = min($0.position, windows - 1 - $0.position), b = min($1.position, windows - 1 - $1.position)
            return (a, $0.position) < (b, $1.position)
        }
        var picked = [Int](), centers = [Int](), unique = Set<Int>()
        for option in options where picked.count < 4 {
            guard picked.allSatisfy({ abs($0 - option.position) >= k / 2 }) else { continue }
            picked.append(option.position)
            for match in option.matches {
                let center = ((match - option.position) % n + n) % n
                if unique.insert(center).inserted { centers.append(center) }
            }
        }
        return centers
    }
    public static func compare(reference: ComparisonInput, query: ComparisonInput, intent: ComparisonIntent) throws -> SequenceComparison {
        let r = Array(reference.bases.utf8), original = Array(query.bases.utf8)
        guard !r.isEmpty, !original.isEmpty, r.count <= 100_000, original.count <= 100_000,
              (r + original).allSatisfy({ "ACGTRYSWKMBDHVN".utf8.contains($0) }) else {
            throw SeqDeckError.message("Comparison requires 1–100,000 uppercase IUPAC DNA bases per input.")
        }
        let circular = reference.topology == .circular, n = r.count
        let doubled = circular ? r + r : r
        // Conservative similarity gate. Every query base participates; no short local match can pass as a full read.
        let limit = max(1, Int(Double(max(intent == .whole ? n : 0, original.count)) * 0.30))
        var candidates = [Candidate](), limited = false, excludedMultiLap = false
        for reverse in [false, true] {
            try Task.checkCancellation()
            let q = reverse ? Array(reverseComplement(query.bases).utf8) : original
            if intent == .whole && !circular {
                let a = try align(q,r,mode: EDLIB_MODE_NW,task: EDLIB_TASK_DISTANCE,limit: limit)
                if a.distance >= 0 { candidates.append(Candidate(start: 0,length:n,reverse:reverse,distance:a.distance)) }
            } else {
                let a = try align(q,doubled,mode: EDLIB_MODE_HW,task: EDLIB_TASK_LOC,limit: limit)
                guard a.distance >= 0 else { continue }
                var seen = Set<String>(), locations = [(Int,Int)]()
                for (start,end) in a.locations where start >= 0 && end >= start {
                    let length = end - start + 1
                    guard intent == .whole || length <= n else { excludedMultiLap = true; continue } // whole mode uses only seed starts; its final path is one lap
                    let start = start % n
                    let key = "\(start):\(length)"
                    if seen.insert(key).inserted { locations.append((start,length)) }
                }
                if locations.count > 64 && (intent == .partial || n > 128) { limited = true }
                if intent == .partial {
                    for (start,length) in locations.prefix(64) { candidates.append(Candidate(start:start,length:length,reverse:reverse,distance:a.distance)) }
                } else {
                    // Compare complete laps with NW. Infix endpoints are useful seeds,
                    // but terminal gaps can make their optimum miss the best rotation.
                    var starts = Set<Int>()
                    for (start,length) in locations.prefix(64) { starts.insert(start); starts.insert((start + length) % n) }
                    var scored = [Int: Int](), tried = Set<Int>()
                    func evaluate(_ start: Int) throws {
                        guard tried.insert(start).inserted else { return }
                        let target = Array(doubled[start..<(start+n)])
                        let cutoff = limit // unit score is a discovery gate, not the affine ranking objective
                        let global = try align(q,target,mode: EDLIB_MODE_NW,task: EDLIB_TASK_DISTANCE,limit:cutoff)
                        if global.distance >= 0 { scored[start] = global.distance }
                    }
                    for start in starts.sorted() {
                        try evaluate(start)
                    }
                    if n <= 128 {
                        // Small references permit a complete cyclic-global search.
                        for start in 0..<n { try evaluate(start) }
                    } else if scored.values.min() != 0 {
                        let seed = scored.min(by: { ($0.value, $0.key) < ($1.value, $1.key) })
                        if let seed {
                            // Correct small origin shifts caused by terminal indels first.
                            let radius = min(seed.value, 16)
                            if radius > 0 {
                                for shift in 1...radius {
                                    try evaluate((seed.key + shift) % n)
                                    try evaluate((seed.key - shift + n) % n)
                                    if scored.values.min() == 0 { break }
                                }
                            }
                        }
                        if scored.values.min() != 0 {
                            // Anchors also provide a fallback if no infix endpoint
                            // yielded a full-lap score within the search limit.
                            let budget = seed?.value ?? limit
                            let centers = circularAnchorCenters(reference:r,query:q,budget:budget)
                            let span = min(budget, seed == nil ? 4 : 32)
                            let cap = seed == nil ? 32 : 96
                            var extra = 0
                            outer: for shift in 0...span {
                                for center in centers {
                                    for signed in (shift == 0 ? [0] : [shift, -shift]) {
                                        let start = ((center + signed) % n + n) % n
                                        if tried.contains(start) { continue }
                                        if extra == cap { limited = true; break outer }
                                        try evaluate(start); extra += 1
                                        if scored.values.min() == 0 { break outer }
                                    }
                                }
                            }
                        }
                    }
                    for (start,distance) in scored { candidates.append(Candidate(start:start,length:n,reverse:reverse,distance:distance)) }
                }
            }
        }
        candidates.sort { a,b in
            if a.distance != b.distance { return a.distance < b.distance }
            if a.reverse != b.reverse { return !a.reverse }
            return a.start < b.start
        }
        // Rank discovered placements with the same affine objective used for their
        // displayed paths. Unit-optimal paths can fragment gaps and are never shown.
        var ranked = [(candidate: Candidate, cost: Int)]()
        var bestCost: Int?
        for candidate in candidates {
            let delta = abs(original.count-candidate.length)
            let lowerBound = max(candidate.distance, delta == 0 ? 0 : delta+5)
            if let bestCost, lowerBound > bestCost { continue }
            let oriented = candidate.reverse ? Array(reverseComplement(query.bases).utf8) : original
            let target = Array(doubled[candidate.start..<(candidate.start+candidate.length)])
            let result = try AffineAlignment.align(query: oriented, reference: target,
                                                   unitDistance: candidate.distance, traceback: false)
            ranked.append((candidate, result.cost))
            bestCost = min(bestCost ?? result.cost, result.cost)
        }
        ranked.sort { a,b in
            if a.cost != b.cost { return a.cost < b.cost }
            if a.candidate.reverse != b.candidate.reverse { return !a.candidate.reverse }
            if a.candidate.start != b.candidate.start { return a.candidate.start < b.candidate.start }
            return a.candidate.length < b.candidate.length
        }
        guard let chosen = ranked.first else {
            let boundedCircular = circular && intent == .whole && n > 128
            let reason = excludedMultiLap
                ? "Optimal partial placement traverses more than one reference lap; use Whole sequence intent for terminal overlap. "
                : boundedCircular
                    ? "No full-circle placement was found in the bounded 30% search; a qualifying rotation may remain unexamined. "
                    : "No placement within the 30% edit-distance limit. "
            return SequenceComparison(reference:reference, query:query,intent:intent,orientation:.forward,columns:[],differences:[],
                editDistance:nil,alignmentCost:nil,alternativePlacements:0,placementSearchLimited:limited || boundedCircular,
                warning: reason + "All \(original.count) query bases remain unaligned; no agreement inferred.")
        }
        let best = chosen.candidate
        let q = best.reverse ? Array(reverseComplement(query.bases).utf8) : original
        let target = Array(doubled[best.start..<(best.start+best.length)])
        let path = try AffineAlignment.align(query:q,reference:target,unitDistance:best.distance,traceback:true)
        guard path.cost == chosen.cost else { throw SeqDeckError.message("Placement/path score mismatch.") }
        var columns = [AlignmentColumn](), ri = 0, qi = 0
        for op in path.path {
            // Canonical ops: 1 consumes query only; 2 consumes reference only.
            let consumesR = op != 1, consumesQ = op != 2
            guard (!consumesR || ri < target.count), (!consumesQ || qi < q.count) else { throw SeqDeckError.message("Invalid alignment path.") }
            let boundary = circular ? (best.start+ri)%n : best.start+ri
            columns.append(AlignmentColumn(referencePosition: consumesR ? boundary : nil,
                queryPosition: consumesQ ? (best.reverse ? original.count-1-qi : qi) : nil,
                referenceBoundary:boundary,referenceBase:consumesR ? target[ri] : nil,queryBase:consumesQ ? q[qi] : nil))
            if consumesR { ri += 1 }; if consumesQ { qi += 1 }
        }
        guard ri == best.length, qi == original.count else { throw SeqDeckError.message("Alignment failed input accounting.") }
        var differences = [ComparisonDifference](), i = 0
        while i < columns.count {
            guard let kind = columns[i].kind else { i += 1; continue }
            let start = i; i += 1
            while i < columns.count && columns[i].kind == kind { i += 1 }
            differences.append(ComparisonDifference(id:start,kind:kind,columns:start..<i))
        }
        let ties = ranked.filter { $0.cost == chosen.cost }.count - 1
        var warnings = [String]()
        if ties > 0 { warnings.append("Placement is not unique: \(ties + 1) equal-score candidates. Displaying one; coordinates are provisional.") }
        if limited { warnings.append("Placement search was capped; additional placements may exist.") }
        if reference.topology == .unknown { warnings.append("Reference topology unknown; treated as an unwrapped linear sequence for this analysis.") }
        let delta = abs(original.count-n)
        let provenLowerBound = delta == 0 ? 0 : delta+5
        let unprovenCircularScore = circular && intent == .whole && n > 128 && chosen.cost > provenLowerBound
        if unprovenCircularScore { warnings.append("Circular rotation search is bounded; a lower affine cost may exist outside examined starts.") }
        let unprovenPartialScore = intent == .partial && chosen.cost > 0
        if unprovenPartialScore {
            warnings.append("Partial placements are seeded by unit edit distance; a lower affine cost may exist outside examined spans.")
        }
        let displayedEdits = columns.reduce(0) { $0 + ($1.referenceBase == $1.queryBase ? 0 : 1) }
        return SequenceComparison(reference:reference,query:query,intent:intent,orientation:best.reverse ? .reverse : .forward,
            columns:columns,differences:differences,editDistance:displayedEdits,alignmentCost:chosen.cost,alternativePlacements:ties,
            placementSearchLimited:limited || unprovenCircularScore || unprovenPartialScore,warning:warnings.isEmpty ? nil : warnings.joined(separator:" "))
    }
}
