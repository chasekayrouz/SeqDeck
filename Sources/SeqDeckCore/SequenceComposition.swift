import Foundation

/// Display-only composition descriptors. They describe stored bases; they are not
/// quality scores and never change a record.
public enum SequenceComposition {
    /// GC fraction of a centered sliding window at `samples` evenly spaced points.
    /// Ambiguous bases stay in the denominator (the stored GC convention). Circular
    /// windows wrap the origin; linear windows are truncated at the ends.
    public static func gcProfile(_ bases: [UInt8], window: Int, samples: Int, circular: Bool) -> [Double] {
        let n = bases.count
        guard n > 0, samples > 0 else { return [] }
        var prefix = [Int](repeating: 0, count: n + 1)
        for (i, base) in bases.enumerated() { prefix[i + 1] = prefix[i] + (base == 67 || base == 71 ? 1 : 0) }
        let w = max(1, min(window, n))
        func gc(_ lower: Int, _ upper: Int) -> Int { // half-open, may extend past ends on circles
            if lower >= 0 && upper <= n { return prefix[upper] - prefix[lower] }
            if lower < 0 { return prefix[upper] + prefix[n] - prefix[n + lower] }
            return prefix[n] - prefix[lower] + prefix[upper - n]
        }
        return (0..<samples).map { index in
            let center = Int((Double(index) + 0.5) / Double(samples) * Double(n))
            var lower = center - w / 2, upper = lower + w
            if !circular { lower = max(0, lower); upper = min(n, upper) }
            return upper > lower ? Double(gc(lower, upper)) / Double(upper - lower) : 0
        }
    }

    /// Runs of one unambiguous base at least `minimum` long. A circular run may cross
    /// the origin and is then reported as one region starting near the end.
    public static func homopolymers(_ bases: [UInt8], minimum: Int = 8, circular: Bool) -> [SequenceRegion] {
        let n = bases.count
        guard n > 0, minimum > 1 else { return [] }
        var runs = [(start: Int, count: Int)]()
        var start = 0
        for i in 1...n {
            if i == n || bases[i] != bases[start] {
                if i - start >= minimum || start == 0 || i == n { runs.append((start, i - start)) }
                start = i
            }
        }
        if circular && runs.count > 1, let first = runs.first, let last = runs.last, bases[0] == bases[n - 1] {
            runs[runs.count - 1] = (last.start, last.count + first.count); runs.removeFirst()
        }
        return runs.filter { $0.count >= minimum && [65, 67, 71, 84].contains(bases[$0.start]) }
            .compactMap { SequenceRegion(start: $0.start, count: min($0.count, n), length: n, circular: circular) }
    }

    public struct RepeatPair: Equatable, Sendable {
        /// Zero-based starts of the two copies and their shared length.
        public let first: Int
        public let second: Int
        public let length: Int
        /// The second copy is the reverse complement of the first.
        public let inverted: Bool
    }

    /// Exact direct and inverted repeats of at least `minimum` bases (minimum ≥ 12,
    /// seeded by unambiguous k-mers). Overlapping self-matches are ignored. At most
    /// `limit` of the longest repeats are returned. Linear coordinates only.
    public static func repeats(_ bases: [UInt8], minimum: Int = 16, limit: Int = 200) throws -> [RepeatPair] {
        let n = bases.count, k = max(12, min(16, minimum))
        guard n >= 2 * k else { return [] }
        func code(_ base: UInt8) -> UInt32? { switch base { case 65: return 0; case 67: return 1; case 71: return 2; case 84: return 3; default: return nil } }
        let full: UInt32 = k == 16 ? .max : (1 << UInt32(2 * k)) - 1
        var forward = [(kmer: UInt32, position: Int32)](), reverse = [(kmer: UInt32, position: Int32)]()
        forward.reserveCapacity(n); reverse.reserveCapacity(n)
        var fwd: UInt32 = 0, rev: UInt32 = 0, valid = 0
        for i in 0..<n {
            if i % 65536 == 0 { try Task.checkCancellation() }
            guard let c = code(bases[i]) else { valid = 0; continue }
            fwd = ((fwd << 2) | c) & full
            rev = (rev >> 2) | ((3 - c) << UInt32(2 * (k - 1)))
            valid += 1
            if valid >= k {
                let start = Int32(i - k + 1)
                forward.append((fwd, start)); reverse.append((rev, start))
            }
        }
        // Stable key sort retains the original ascending position order for equal seeds.
        var scratch = [(kmer: UInt32, position: Int32)](repeating: (0, 0), count: forward.count)
        for shift in [0, 16] {
            try Task.checkCancellation()
            var buckets = [Int](repeating: 0, count: 65536)
            for (i, entry) in forward.enumerated() {
                if i % 65536 == 0 { try Task.checkCancellation() }
                buckets[Int((entry.kmer >> shift) & 65535)] += 1
            }
            var offset = 0
            for i in buckets.indices { let count = buckets[i]; buckets[i] = offset; offset += count }
            for (i, entry) in forward.enumerated() {
                if i % 65536 == 0 { try Task.checkCancellation() }
                let key = Int((entry.kmer >> shift) & 65535)
                scratch[buckets[key]] = entry; buckets[key] += 1
            }
            swap(&forward, &scratch)
        }
        scratch = []
        try Task.checkCancellation()
        // Seed pairs, capped so a very repetitive genome stays bounded.
        let cap = 2_000_000
        var direct = [(diagonal: Int, position: Int)](), inverted = [(anti: Int, position: Int)]()
        var index = 0
        while index < forward.count && direct.count < cap {
            if index % 8192 == 0 { try Task.checkCancellation() }
            var end = index + 1
            while end < forward.count && forward[end].kmer == forward[index].kmer {
                if end % 65536 == 0 { try Task.checkCancellation() }; end += 1
            }
            if end - index > 1 && end - index <= 64 {
                for a in index..<end { for b in (a + 1)..<end {
                    let p = Int(forward[a].position), q = Int(forward[b].position)
                    if q - p >= k { direct.append((q - p, p)) }
                } }
            }
            index = end
        }
        // Inverted: a k-mer whose reverse complement occurs elsewhere.
        func lookup(_ kmer: UInt32) -> Range<Int> {
            var low = 0, high = forward.count
            while low < high { let mid = (low + high) / 2; if forward[mid].kmer < kmer { low = mid + 1 } else { high = mid } }
            var end = low
            while end < forward.count && forward[end].kmer == kmer && end - low <= 64 { end += 1 }
            // Seeds more frequent than 64 copies are skipped, as for direct repeats.
            return end - low > 64 ? low..<low : low..<end
        }
        for entry in reverse where inverted.count < cap {
            for match in lookup(entry.kmer) {
                let p = Int(entry.position), q = Int(forward[match].position)
                if q >= p + k { inverted.append((p + q, p)) }
            }
        }
        try Task.checkCancellation()
        var pairs = [RepeatPair]()
        direct.sort { ($0.diagonal, $0.position) < ($1.diagonal, $1.position) }
        var i = 0
        while i < direct.count {
            var j = i
            while j + 1 < direct.count && direct[j + 1].diagonal == direct[i].diagonal && direct[j + 1].position == direct[j].position + 1 { j += 1 }
            // Tandem arrays would otherwise overlap themselves; cap at the copy spacing.
            let length = min(direct[j].position - direct[i].position + k, direct[i].diagonal)
            if length >= minimum { pairs.append(RepeatPair(first: direct[i].position, second: direct[i].position + direct[i].diagonal, length: length, inverted: false)) }
            i = j + 1
        }
        inverted.sort { ($0.anti, $0.position) < ($1.anti, $1.position) }
        i = 0
        while i < inverted.count {
            var j = i
            while j + 1 < inverted.count && inverted[j + 1].anti == inverted[i].anti && inverted[j + 1].position == inverted[j].position + 1 { j += 1 }
            let length = inverted[j].position - inverted[i].position + k
            let first = inverted[i].position, second = inverted[i].anti - inverted[j].position
            if length >= minimum && second >= first + length { pairs.append(RepeatPair(first: first, second: second, length: length, inverted: true)) }
            i = j + 1
        }
        return Array(pairs.sorted { ($0.length, -$0.first) > ($1.length, -$1.first) }.prefix(limit))
    }
}
