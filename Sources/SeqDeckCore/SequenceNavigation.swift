import Foundation

/// Pure, transient coordinates. Stored FeatureLocation expressions remain authoritative.
public struct SequenceRegion: Equatable, Sendable {
    public let start: Int
    public let count: Int
    public let length: Int
    public init?(start: Int, count: Int, length: Int, circular: Bool) {
        guard length > 0, start >= 0, start < length, count > 0, count <= length,
              circular || count <= length - start else { return nil }
        self.start = start; self.count = count; self.length = length
    }
    public var ranges: [Range<Int>] {
        let first = start..<min(length, start + count)
        return start + count > length ? [first, 0..<(start + count - length)] : [first]
    }
    public var endInclusive: Int { (start + count - 1) % length }
}

public struct SequenceSelection: Equatable, Sendable {
    public enum Source: Equatable, Sendable { case manual, feature(String), motif, digest }
    public let ranges: [Range<Int>] // reference traversal order, including a possible origin crossing
    public let region: SequenceRegion?
    public let source: Source
    public let copyUnavailable: String?
    public init(region: SequenceRegion, source: Source = .manual) {
        ranges = region.ranges; self.region = region; self.source = source; copyUnavailable = nil
    }
    public init(feature: SequenceFeature, length: Int, circular: Bool) {
        var segments = feature.location.segments
        // Complement reverses expression order. Reference copy undoes that reversal.
        if !segments.isEmpty && segments.allSatisfy({ $0.strand == .reverse }) { segments.reverse() }
        ranges = segments.map(\.range)
        source = .feature(feature.id)
        if feature.location.hasUnresolvedParts { copyUnavailable = "This feature contains unresolved sequence." }
        else if Self.hasOrder(feature.location) { copyUnavailable = "Ordered feature pieces cannot be concatenated as a known sequence." }
        else if segments.isEmpty { copyUnavailable = "This feature does not occupy nucleotide bases." }
        else if Set(segments.map { $0.strand.rawValue }).count > 1 { copyUnavailable = "This feature has mixed strand pieces; a single reference traversal is undefined." }
        else { copyUnavailable = nil }
        let count = ranges.reduce(0) { $0 + $1.count }
        if let first = ranges.first, let candidate = SequenceRegion(start: first.lowerBound, count: count, length: length, circular: circular), candidate.ranges == ranges {
            region = candidate
        } else { region = nil }
    }
    /// Selects the nucleotides of one codon, given in biological traversal order.
    /// A codon split by a join keeps its separate pieces; copy follows reference order.
    /// `reverse` is the strand of the codon's feature; it is never inferred from spacing,
    /// because a codon split by a long intron can span more than half the molecule.
    public init?(codon positions: [Int], reverse: Bool, length: Int, circular: Bool) {
        self.init(positions: positions, reverse: reverse, length: length, circular: circular, source: .manual)
    }
    /// Selects arbitrary nucleotides given in biological order (a codon, or a peptide
    /// crossing a join), keeping separate pieces rather than a bounding span.
    public init?(positions: [Int], reverse: Bool, length: Int, circular: Bool, source: Source) {
        guard !positions.isEmpty, positions.allSatisfy({ $0 >= 0 && $0 < length }) else { return nil }
        let ordered = reverse ? positions.reversed() : positions
        var ranges = [Range<Int>]()
        for position in ordered {
            if let last = ranges.last, last.upperBound == position { ranges[ranges.count - 1] = last.lowerBound..<(position + 1) }
            else { ranges.append(position..<(position + 1)) }
        }
        self.ranges = ranges; self.source = source; copyUnavailable = nil
        let count = ranges.reduce(0) { $0 + $1.count }
        if let candidate = SequenceRegion(start: ranges[0].lowerBound, count: count, length: length, circular: circular), candidate.ranges == ranges {
            region = candidate
        } else { region = nil }
    }
    private static func hasOrder(_ location: FeatureLocation) -> Bool {
        switch location {
        case .order: return true
        case .join(let parts): return parts.contains(where: hasOrder)
        case .complement(let part): return hasOrder(part)
        default: return false
        }
    }
    public var count: Int { ranges.reduce(0) { $0 + $1.count } }
    public func contains(_ base: Int) -> Bool { ranges.contains { $0.contains(base) } }
    public func copiedBases(_ bytes: [UInt8], reverse: Bool = false) -> String? {
        guard copyUnavailable == nil, !ranges.isEmpty,
              ranges.allSatisfy({ $0.lowerBound >= 0 && $0.upperBound <= bytes.count }) else { return nil }
        let selected = ranges.flatMap { Array(bytes[$0]) }
        return String(decoding: reverse ? DNAAlphabet.reverseComplement(selected) : selected, as: UTF8.self)
    }
}

public enum DNAAlphabet {
    private static let complements = Dictionary(uniqueKeysWithValues: zip("ACGTRYSWKMBDHVN".utf8, "TGCAYRSWMKVHDBN".utf8))
    public static func complement(_ base: UInt8) -> UInt8 { complements[base] ?? base }
    public static func reverseComplement(_ bases: [UInt8]) -> [UInt8] { bases.reversed().map(complement) }
    public static func normalizeMotif(_ text: String) throws -> [UInt8] {
        var result = [UInt8]()
        for scalar in text.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            let value = scalar.value
            let upper = value >= 97 && value <= 122 ? value - 32 : value
            guard upper < 128, complements[UInt8(upper)] != nil else {
                throw SeqDeckError.message("Use DNA letters only (ACGTRYSWKMBDHVN); spaces and line breaks are ignored.")
            }
            result.append(UInt8(upper))
        }
        return result
    }
}

/// Anchor survives extensions; views decide whether a gesture follows display order or a circle.
public struct SequenceSelectionState: Equatable, Sendable {
    public private(set) var selected: SequenceSelection?
    public private(set) var anchor: SequenceSelection?
    public init() {}
    public mutating func clear() { selected = nil; anchor = nil }
    public mutating func updateDrag(_ value: SequenceSelection, length: Int) {
        if anchor == nil { select(value, length: length) } else { selected = value }
    }
    public mutating func select(_ value: SequenceSelection, extending: Bool = false, circularShortest: Bool = false, length: Int) {
        guard extending, let anchor, !anchor.ranges.isEmpty, !value.ranges.isEmpty else {
            selected = value
            if case .feature = value.source { anchor = value }
            else if let base = value.ranges.first?.lowerBound, let region = SequenceRegion(start: base, count: 1, length: length, circular: false) { anchor = SequenceSelection(region: region) }
            else { anchor = nil }
            return
        }
        // Feature-to-feature extension encloses both annotations; a base endpoint instead
        // extends from the first reference-traversal base of the original selection.
        let anchorRanges: [Range<Int>]
        if case .feature = value.source { anchorRanges = anchor.ranges }
        else { let base = anchor.ranges[0].lowerBound; anchorRanges = [base..<(base+1)] }
        let ranges = (anchorRanges + value.ranges).sorted { $0.lowerBound < $1.lowerBound }
        var merged = [Range<Int>]()
        for r in ranges {
            if let last = merged.last, r.lowerBound <= last.upperBound { merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound) }
            else { merged.append(r) }
        }
        var start = merged[0].lowerBound, count = merged.last!.upperBound - start
        if circularShortest {
            // Exclude the largest empty gap. Equal arcs prefer forward from the anchor.
            var largest = -1
            for i in merged.indices {
                let next = merged[(i + 1) % merged.count].lowerBound
                let gap = (i + 1 == merged.count ? next + length : next) - merged[i].upperBound
                if gap > largest || (gap == largest && next == anchor.ranges.first?.lowerBound) {
                    largest = gap; start = next; count = length - gap
                }
            }
        }
        if let region = SequenceRegion(start: start, count: count, length: length, circular: circularShortest) {
            selected = SequenceSelection(region: region)
        }
    }
}

public struct MotifHit: Equatable, Sendable {
    public let region: SequenceRegion
    public let reverse: Bool
    /// Substitutions plus indels for approximate matches; zero for exact hits.
    public var edits = 0
    /// Nucleotides in biological order when a hit is not one contiguous region
    /// (a peptide crossing a join). Selection then uses these pieces, never the hull.
    public var positions: [Int]? = nil
    /// Where a protein hit was found, e.g. a CDS name or "frame +2".
    public var label: String? = nil
    public init(region: SequenceRegion, reverse: Bool, edits: Int = 0, positions: [Int]? = nil, label: String? = nil) {
        self.region = region; self.reverse = reverse; self.edits = edits; self.positions = positions; self.label = label
    }
    /// Reference-order pieces covered by this hit.
    public var pieces: [Range<Int>] {
        guard let positions, let selection = SequenceSelection(codon: positions, reverse: reverse, length: region.length, circular: true) else { return region.ranges }
        return selection.ranges
    }
}
public struct MotifResults: Sendable {
    public let hits: [MotifHit]
    public let coverage: [Range<Int>] // sorted disjoint union for logarithmic paint lookup
    /// Per-strand unions. A palindromic motif matches both strands at every hit.
    public let forwardCoverage: [Range<Int>]
    public let reverseCoverage: [Range<Int>]
    public init(hits: [MotifHit], coverage: [Range<Int>], forwardCoverage: [Range<Int>]? = nil, reverseCoverage: [Range<Int>]? = nil) {
        self.hits = hits; self.coverage = coverage
        self.forwardCoverage = forwardCoverage ?? coverage; self.reverseCoverage = reverseCoverage ?? coverage
    }
    /// Results for hits of any length or shape. Hits are ordered by start then strand;
    /// coverage merges every hit's reference pieces.
    public static func build(hits: [MotifHit], palindrome: Bool) -> MotifResults {
        let ordered = hits.sorted { ($0.region.start, $0.reverse ? 1 : 0, $0.region.count) < ($1.region.start, $1.reverse ? 1 : 0, $1.region.count) }
        func merge(_ subset: [MotifHit]) -> [Range<Int>] {
            let pieces = subset.flatMap(\.pieces).sorted { $0.lowerBound < $1.lowerBound }
            var merged = [Range<Int>]()
            for piece in pieces {
                if let last = merged.last, piece.lowerBound <= last.upperBound { merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, piece.upperBound) }
                else { merged.append(piece) }
            }
            return merged
        }
        // A palindrome matches both strands at every hit, whichever strand it was reported on.
        let all = merge(ordered)
        let forward = palindrome ? all : merge(ordered.filter { !$0.reverse })
        let reverse = palindrome ? all : merge(ordered.filter(\.reverse))
        return MotifResults(hits: ordered, coverage: all, forwardCoverage: forward, reverseCoverage: reverse)
    }
    /// The same results as `build`, with cancellation checks for large hit counts.
    public static func buildCancellable(hits: [MotifHit], palindrome: Bool) throws -> MotifResults {
        try Task.checkCancellation()
        let ordered = hits.sorted { ($0.region.start, $0.reverse ? 1 : 0, $0.region.count) < ($1.region.start, $1.reverse ? 1 : 0, $1.region.count) }
        try Task.checkCancellation()
        func merge(_ subset: [MotifHit]) throws -> [Range<Int>] {
            var pieces = [Range<Int>]()
            for (i, hit) in subset.enumerated() { if i % 8192 == 0 { try Task.checkCancellation() }; pieces.append(contentsOf: hit.pieces) }
            pieces.sort { $0.lowerBound < $1.lowerBound }
            var merged = [Range<Int>]()
            for (i, piece) in pieces.enumerated() {
                if i % 8192 == 0 { try Task.checkCancellation() }
                if let last = merged.last, piece.lowerBound <= last.upperBound { merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, piece.upperBound) }
                else { merged.append(piece) }
            }
            return merged
        }
        let all = try merge(ordered)
        let forward = palindrome ? all : try merge(ordered.filter { !$0.reverse })
        let reverse = palindrome ? all : try merge(ordered.filter(\.reverse))
        return MotifResults(hits: ordered, coverage: all, forwardCoverage: forward, reverseCoverage: reverse)
    }
    public func contains(_ base: Int) -> Bool { Self.contains(base, ranges: coverage) }
    public static func contains(_ base: Int, ranges: [Range<Int>]) -> Bool {
        var low = 0, high = ranges.count
        while low < high { let middle = (low + high) / 2; if ranges[middle].upperBound <= base { low = middle + 1 } else { high = middle } }
        return low < ranges.count && ranges[low].contains(base)
    }
    public static func cycle(_ index: Int?, by offset: Int, count: Int) -> Int? {
        guard count > 0 else { return nil }
        guard let index else { return offset < 0 ? count - 1 : 0 }
        return ((index + offset) % count + count) % count
    }
}
public enum MotifSearch {
    /// KMP visits each reference base once per orientation, including at most m-1 origin bases.
    public static func find(_ pattern: [UInt8], in dna: [UInt8], circular: Bool) throws -> MotifResults {
        guard !pattern.isEmpty, pattern.count <= dna.count else { return MotifResults(hits: [], coverage: []) }
        func positions(_ p: [UInt8]) throws -> [Int] {
            var prefix = [Int](repeating: 0, count: p.count), j = 0
            if p.count > 1 {
                for i in 1..<p.count {
                    while j > 0 && p[i] != p[j] { j = prefix[j - 1] }
                    if p[i] == p[j] { j += 1 }; prefix[i] = j
                }
            }
            var result = [Int](); j = 0
            for i in 0..<(dna.count + (circular ? p.count - 1 : 0)) {
                if i % 4096 == 0 { try Task.checkCancellation() }
                let byte = dna[i % dna.count]
                while j > 0 && byte != p[j] { j = prefix[j - 1] }
                if byte == p[j] { j += 1 }
                if j == p.count { result.append(i + 1 - p.count); j = prefix[j - 1] }
            }
            return result
        }
        let forward = try positions(pattern), reversePattern = DNAAlphabet.reverseComplement(pattern)
        let reverse = reversePattern == pattern ? [] : try positions(reversePattern)
        var a = 0, b = 0, hits = [MotifHit]()
        hits.reserveCapacity(forward.count + reverse.count)
        while a < forward.count || b < reverse.count {
            if (a + b) % 4096 == 0 { try Task.checkCancellation() }
            let isReverse = a == forward.count || (b < reverse.count && reverse[b] < forward[a])
            let start = isReverse ? reverse[b] : forward[a]
            if isReverse { b += 1 } else { a += 1 }
            let region = SequenceRegion(start: start, count: pattern.count, length: dna.count, circular: circular)!
            hits.append(MotifHit(region: region, reverse: isReverse))
        }
        let palindrome = reversePattern == pattern
        let all = try union(hits.lazy.map(\.region.start), count: pattern.count, length: dna.count)
        let forwardOnly = try union(hits.lazy.filter { !$0.reverse }.map(\.region.start), count: pattern.count, length: dna.count)
        let reverseOnly = palindrome ? forwardOnly : try union(hits.lazy.filter(\.reverse).map(\.region.start), count: pattern.count, length: dna.count)
        return MotifResults(hits: hits, coverage: all, forwardCoverage: forwardOnly, reverseCoverage: reverseOnly)
    }
    /// Sorted disjoint union of equal-length hits given in ascending start order.
    /// Circular tails beyond the molecule end fold onto the origin.
    static func union<S: Sequence>(_ starts: S, count: Int, length: Int) throws -> [Range<Int>] where S.Element == Int {
        var coverage = [Range<Int>](), wrappedEnd = 0, visited = 0
        for start in starts {
            visited += 1; if visited % 4096 == 0 { try Task.checkCancellation() }
            wrappedEnd = max(wrappedEnd, start + count - length)
            let range = start..<min(length, start + count)
            if let last = coverage.last, range.lowerBound <= last.upperBound { coverage[coverage.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound) }
            else { coverage.append(range) }
        }
        // All wrapped tails share zero; combine once with already ordered reference coverage.
        if wrappedEnd > 0 {
            var head = 0..<wrappedEnd, consumed = 0
            for range in coverage { if range.lowerBound > head.upperBound { break }; head = 0..<max(head.upperBound, range.upperBound); consumed += 1 }
            coverage = [head] + coverage.dropFirst(consumed)
        }
        return coverage
    }
}
