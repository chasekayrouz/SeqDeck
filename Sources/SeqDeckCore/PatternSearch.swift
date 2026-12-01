import Foundation

/// Which strands a nucleotide search reports.
public enum StrandScope: String, CaseIterable, Sendable { case both = "Both strands", forward = "Forward", reverse = "Reverse" }

/// Options for nucleotide pattern search. Literal exact search remains `MotifSearch`.
public struct PatternOptions: Equatable, Sendable {
    /// IUPAC symbols in the query stand for every base they represent. A stored
    /// ambiguous base matches only when every base it can be is allowed (as restriction
    /// analysis does), so a stored N never satisfies a specific query base.
    public var iupac = false
    /// Maximum substitutions (or edits when `indels` is true) per hit.
    public var mismatches = 0
    public var indels = false
    public var strands: StrandScope = .both
    public init(iupac: Bool = false, mismatches: Int = 0, indels: Bool = false, strands: StrandScope = .both) {
        self.iupac = iupac; self.mismatches = mismatches; self.indels = indels; self.strands = strands
    }
    public var isLiteralExact: Bool { !iupac && mismatches == 0 }
}

public enum PatternSearch {
    /// Gapped approximate search uses a 64-bit Myers bit-vector.
    public static let maximumGappedLength = 64
    public static let maximumMismatches = 3

    static func mask(_ base: UInt8) -> UInt8 {
        switch base {
        case 65: return 1; case 67: return 2; case 71: return 4; case 84: return 8
        case 82: return 5; case 89: return 10; case 83: return 6; case 87: return 9
        case 75: return 12; case 77: return 3; case 66: return 14; case 68: return 13
        case 72: return 11; case 86: return 7; case 78: return 15
        default: return 0
        }
    }

    /// Nucleotide search on both strands (as scoped) of a linear or circular molecule.
    public static func find(_ pattern: [UInt8], in dna: [UInt8], circular: Bool, options: PatternOptions) throws -> MotifResults {
        let n = dna.count, m = pattern.count
        guard m > 0, n > 0 else { return MotifResults(hits: [], coverage: []) }
        guard options.mismatches >= 0, options.mismatches <= maximumMismatches else { throw SeqDeckError.message("Allow at most \(maximumMismatches) mismatches.") }
        let gappedSearch = options.indels && options.mismatches > 0
        if gappedSearch && m > maximumGappedLength {
            throw SeqDeckError.message("Searches with gaps support motifs up to \(maximumGappedLength) bases.")
        }
        if gappedSearch && 2 * options.mismatches >= m {
            throw SeqDeckError.message("Allow fewer edits: with gaps, a \(m)-base motif supports at most \((m - 1) / 2).")
        }
        // A hit may not wrap a circle more than once, and a linear hit needs room to fit.
        guard circular ? m <= n : m <= n + (gappedSearch ? options.mismatches : 0) else { return MotifResults(hits: [], coverage: []) }
        if options.isLiteralExact {
            let exact = try MotifSearch.find(pattern, in: dna, circular: circular)
            return scope(exact.hits, options: options, palindrome: DNAAlphabet.reverseComplement(pattern) == pattern)
        }
        let reversePattern = DNAAlphabet.reverseComplement(pattern)
        let palindrome = reversePattern == pattern
        // Ungapped circular scans read once around plus a tail long enough for one hit.
        // Gapped circular scans instead read a lead from the molecule's end first, so every
        // end position is scored once with full left context (no clipped origin duplicates).
        let tail = circular && !gappedSearch ? min(n, m + options.mismatches) - 1 : 0
        let lead = circular && gappedSearch ? min(n, m + options.mismatches) - 1 : 0
        let target = (0..<(lead + n + tail)).map { mask(dna[(($0 - lead) % n + n) % n]) }
        // A palindrome is searched once; its hits stand for both strands.
        var passes = [(Bool, [UInt8])]()
        if palindrome { passes = [(options.strands == .reverse, pattern)] }
        else {
            if options.strands != .reverse { passes.append((false, pattern)) }
            if options.strands != .forward { passes.append((true, reversePattern)) }
        }
        var hits = [MotifHit]()
        for (reverse, query) in passes {
            let found = gappedSearch
                ? try gapped(query.map(mask), target, n: n, lead: lead, circular: circular, k: options.mismatches, iupac: options.iupac)
                : try ungapped(query.map(mask), target, n: n, k: options.mismatches, iupac: options.iupac)
            for (start, count, edits) in found {
                guard let region = SequenceRegion(start: start, count: min(count, n), length: n, circular: circular) else { continue }
                hits.append(MotifHit(region: region, reverse: reverse, edits: edits))
            }
        }
        return try MotifResults.buildCancellable(hits: hits, palindrome: palindrome)
    }

    private static func scope(_ hits: [MotifHit], options: PatternOptions, palindrome: Bool) -> MotifResults {
        switch options.strands {
        case .both: return MotifResults.build(hits: hits, palindrome: palindrome)
        case .forward: return MotifResults.build(hits: hits.filter { !$0.reverse }, palindrome: palindrome)
        case .reverse:
            let kept = palindrome ? hits.map { MotifHit(region: $0.region, reverse: true, edits: $0.edits) } : hits.filter(\.reverse)
            return MotifResults.build(hits: kept, palindrome: palindrome)
        }
    }

    /// A target base satisfies a query symbol. Literal mode compares symbols exactly.
    @inline(__always) private static func matches(_ query: UInt8, _ target: UInt8, iupac: Bool) -> Bool {
        iupac ? (target != 0 && target & ~query == 0) : query == target
    }

    /// Exact IUPAC matching. Motifs up to 64 symbols use a Shift-And bit-vector (one pass,
    /// no backtracking on low-complexity sequence); longer motifs scan directly.
    private static func iupacExact(_ query: [UInt8], _ target: [UInt8], n: Int) throws -> [(Int, Int, Int)] {
        let m = query.count
        var result = [(Int, Int, Int)]()
        guard target.count >= m else { return result }
        if m <= 64 {
            var masks = [UInt64](repeating: 0, count: 16)
            for symbol in 0..<16 { for (i, q) in query.enumerated() where matches(q, UInt8(symbol), iupac: true) { masks[symbol] |= 1 << UInt64(i) } }
            let accept: UInt64 = 1 << UInt64(m - 1)
            var state: UInt64 = 0
            for (j, t) in target.enumerated() {
                if j % 65536 == 0 { try Task.checkCancellation() }
                state = ((state << 1) | 1) & masks[Int(t & 15)]
                if state & accept != 0 { let start = j - m + 1; if start < n { result.append((start, m, 0)) } }
            }
            return result
        }
        for start in 0...(target.count - m) where start < n {
            if start % 8192 == 0 { try Task.checkCancellation() }
            var ok = true
            for offset in 0..<m where !matches(query[offset], target[start + offset], iupac: true) { ok = false; break }
            if ok { result.append((start, m, 0)) }
        }
        return result
    }

    /// Substitution-only search with early exit once k is exceeded.
    private static func ungapped(_ query: [UInt8], _ target: [UInt8], n: Int, k: Int, iupac: Bool) throws -> [(Int, Int, Int)] {
        let m = query.count
        if k == 0 && iupac { return try iupacExact(query, target, n: n) }
        var result = [(Int, Int, Int)]()
        guard target.count >= m else { return result }
        for start in 0...(target.count - m) where start < n {
            if start % 8192 == 0 { try Task.checkCancellation() }
            var mismatches = 0
            for offset in 0..<m where !matches(query[offset], target[start + offset], iupac: iupac) {
                mismatches += 1
                if mismatches > k { break }
            }
            if mismatches <= k { result.append((start, m, mismatches)) }
        }
        return result
    }

    /// Myers bit-parallel approximate matching (edit distance ≤ k). Within each run of
    /// acceptable ends, local score minima are taken best-first and kept when their
    /// recovered span does not overlap a hit already accepted, so separate occurrences
    /// closer than a motif length are all reported. Starts are recovered by a small
    /// semi-global alignment. Target positions before `lead` are context only.
    private static func gapped(_ query: [UInt8], _ target: [UInt8], n: Int, lead: Int, circular: Bool, k: Int, iupac: Bool) throws -> [(Int, Int, Int)] {
        let m = query.count
        var peq = [UInt64](repeating: 0, count: 16)
        for symbol in 0..<16 {
            var bits: UInt64 = 0
            for (i, q) in query.enumerated() where matches(q, UInt8(symbol), iupac: iupac) { bits |= 1 << UInt64(i) }
            peq[symbol] = bits
        }
        var pv: UInt64 = m == 64 ? ~0 : (1 << UInt64(m)) - 1, mv: UInt64 = 0, score = m
        let high: UInt64 = 1 << UInt64(m - 1)
        var ends = [(end: Int, score: Int)]()
        for (j, t) in target.enumerated() {
            if j % 8192 == 0 { try Task.checkCancellation() }
            let eq = peq[Int(t & 15)]
            let xv = eq | mv
            let xh = (((eq & pv) &+ pv) ^ pv) | eq
            var ph = mv | ~(xh | pv)
            var mh = pv & xh
            if ph & high != 0 { score += 1 } else if mh & high != 0 { score -= 1 }
            ph <<= 1; mh <<= 1
            pv = mh | ~(xv | ph); mv = ph & xv
            if score <= k && j >= lead { ends.append((j, score)) }
        }
        var accepted = [(span: ClosedRange<Int>, cost: Int)]()
        var runStart = 0
        while runStart < ends.count {
            if runStart % 512 == 0 { try Task.checkCancellation() }
            var runEnd = runStart + 1
            while runEnd < ends.count && ends[runEnd].end == ends[runEnd - 1].end + 1 { runEnd += 1 }
            let minima = (runStart..<runEnd).filter { i in
                (i == runStart || ends[i - 1].score >= ends[i].score) && (i + 1 == runEnd || ends[i + 1].score >= ends[i].score)
            }.sorted { (ends[$0].score, ends[$0].end) < (ends[$1].score, ends[$1].end) }
            var runAccepted = [ClosedRange<Int>]()
            for (checked, i) in minima.enumerated() where !runAccepted.contains(where: { $0.contains(ends[i].end) }) {
                if checked % 256 == 0 { try Task.checkCancellation() }
                let end = ends[i].end, span: ClosedRange<Int>, cost: Int
                if ends[i].score == 0 && end - m + 1 >= 0 {
                    // A zero-edit end is an exact occurrence; its start needs no alignment.
                    span = (end - m + 1)...end; cost = 0
                } else {
                    let windowStart = max(0, end - m - k + 1)
                    let aligned = alignToEnd(query, Array(target[windowStart...end]), iupac: iupac)
                    span = (windowStart + aligned.start)...end; cost = aligned.cost
                }
                guard cost <= k, !runAccepted.contains(where: { $0.overlaps(span) }) else { continue }
                runAccepted.append(span); accepted.append((span, cost))
            }
            runStart = runEnd
        }
        // Map to molecule coordinates. On a circle the first and last hits can meet across
        // the seam; keep the cheaper of any pair that overlaps there.
        var hits = accepted.map { (start: (($0.span.lowerBound - lead) % n + n) % n, count: $0.span.count, cost: $0.cost) }
            .filter { circular || $0.start + $0.count <= n }
        hits.sort { $0.start < $1.start }
        if circular, hits.count > 1 {
            func overlaps(_ a: (start: Int, count: Int, cost: Int), _ b: (start: Int, count: Int, cost: Int)) -> Bool {
                let aEnd = a.start + a.count, bEnd = b.start + b.count
                return (a.start < bEnd && b.start < aEnd) || (aEnd > n && b.start < aEnd - n) || (bEnd > n && a.start < bEnd - n)
            }
            var i = hits.count - 1
            while i > 0, hits.count > 1 {
                let first = hits[0], last = hits[i]
                guard overlaps(first, last) else { break }
                if last.cost <= first.cost { hits.removeFirst() } else { hits.remove(at: i) }
                i = hits.count - 1
            }
        }
        return hits.map { ($0.start, $0.count, $0.cost) }
    }

    /// Semi-global alignment of the whole query ending at the window's last base, with
    /// a free start inside the window. Ties prefer the later start (the shorter hit).
    static func alignToEnd(_ query: [UInt8], _ window: [UInt8], iupac: Bool) -> (start: Int, cost: Int) {
        let columns = window.count
        var cost = [Int](repeating: 0, count: columns + 1), origin = Array(0...columns)
        var nextCost = cost, nextOrigin = origin
        for i in 1...query.count {
            nextCost[0] = i; nextOrigin[0] = 0
            for j in 1...max(1, columns) where columns > 0 {
                var bestCost = cost[j - 1] + (matches(query[i - 1], window[j - 1], iupac: iupac) ? 0 : 1), bestOrigin = origin[j - 1]
                if cost[j] + 1 < bestCost || (cost[j] + 1 == bestCost && origin[j] > bestOrigin) { bestCost = cost[j] + 1; bestOrigin = origin[j] }
                if nextCost[j - 1] + 1 < bestCost || (nextCost[j - 1] + 1 == bestCost && nextOrigin[j - 1] > bestOrigin) { bestCost = nextCost[j - 1] + 1; bestOrigin = nextOrigin[j - 1] }
                nextCost[j] = bestCost; nextOrigin[j] = bestOrigin
            }
            swap(&cost, &nextCost); swap(&origin, &nextOrigin)
        }
        return (origin[columns], cost[columns])
    }

    static func editDistance(_ query: [UInt8], _ target: [UInt8], iupac: Bool) -> Int {
        var previous = Array(0...target.count), current = [Int](repeating: 0, count: target.count + 1)
        for i in 1...max(1, query.count) where !query.isEmpty {
            current[0] = i
            for j in stride(from: 1, through: target.count, by: 1) {
                let substitution = previous[j - 1] + (matches(query[i - 1], target[j - 1], iupac: iupac) ? 0 : 1)
                current[j] = min(substitution, previous[j] + 1, current[j - 1] + 1)
            }
            swap(&previous, &current)
        }
        return query.isEmpty ? target.count : previous[target.count]
    }
}

/// Peptide search in DNA-derived translations. Hits are DNA coordinates.
public enum ProteinSearch {
    public static let alphabet = Set("ACDEFGHIKLMNPQRSTVWY*X")

    public static func normalize(_ text: String) throws -> [Character] {
        var result = [Character]()
        for character in text.uppercased() where !character.isWhitespace {
            guard alphabet.contains(character) else { throw SeqDeckError.message("Use one-letter amino acids (X matches any, * is stop).") }
            result.append(character)
        }
        return result
    }

    private static func occurrences(_ peptide: [Character], in protein: [Character]) -> [Int] {
        guard !peptide.isEmpty, protein.count >= peptide.count else { return [] }
        var found = [Int]()
        for start in 0...(protein.count - peptide.count) {
            var ok = true
            // X stands for any amino acid, never a stop.
            for (offset, residue) in peptide.enumerated() where residue == "X" ? protein[start + offset] == "*" : protein[start + offset] != residue { ok = false; break }
            if ok { found.append(start) }
        }
        return found
    }

    /// Searches every supported CDS translation and all six reading frames. A frame hit
    /// at the same DNA as a CDS hit is reported once, labeled with the CDS.
    public static func find(_ peptide: [Character], dna: [UInt8], circular: Bool, features: [SequenceFeature], strands: StrandScope = .both) throws -> MotifResults {
        let n = dna.count
        guard !peptide.isEmpty, n >= 3 else { return MotifResults(hits: [], coverage: []) }
        var hits = [MotifHit](), seen = Set<String>()
        func add(_ positions: [Int], reverse: Bool, label: String) {
            if reverse ? strands == .forward : strands == .reverse { return }
            let key = "\(reverse)|\(positions.first!)|\(positions.last!)"
            guard seen.insert(key).inserted else { return }
            let lower: Int, span: Int
            if circular {
                lower = reverse ? positions.last! : positions.first!
                span = reverse ? (positions.first! - positions.last! + n) % n + 1 : (positions.last! - positions.first! + n) % n + 1
            } else {
                // Linear joins may list pieces out of genomic order; use the full extent.
                lower = positions.min()!; span = positions.max()! - lower + 1
            }
            guard let region = SequenceRegion(start: lower, count: min(span, n), length: n, circular: circular) else { return }
            let contiguous = region.count == positions.count
            hits.append(MotifHit(region: region, reverse: reverse, positions: contiguous ? nil : positions, label: label))
        }
        for feature in features where feature.type == "CDS" {
            try Task.checkCancellation()
            guard let translation = Translation.evaluate(feature, dna: dna), !translation.codons.isEmpty else { continue }
            let protein = translation.codons.map { Character($0.aminoAcid) }
            let reverse = feature.location.segments.allSatisfy { $0.strand == .reverse }
            for (i, start) in occurrences(peptide, in: protein).enumerated() {
                if i % 1024 == 0 { try Task.checkCancellation() }
                add(translation.codons[start..<(start + peptide.count)].flatMap(\.positions), reverse: reverse, label: feature.displayLabel)
            }
        }
        // Six frames; circular frames read once around plus enough to finish a peptide.
        let extra = circular ? min(n, 3 * peptide.count + 2) : 0
        for reverse in [false, true] {
            let strand = reverse ? DNAAlphabet.reverseComplement(dna) : dna
            for frame in 0..<3 {
                try Task.checkCancellation()
                var protein = [Character](), origins = [Int]()
                var offset = frame
                while offset + 3 <= n + extra {
                    if (offset - frame) % 24576 == 0 { try Task.checkCancellation() }
                    protein.append(Translation.residue(strand[offset % n], strand[(offset + 1) % n], strand[(offset + 2) % n]))
                    origins.append(offset); offset += 3
                }
                for (i, start) in occurrences(peptide, in: protein).enumerated() where origins[start] < n {
                    if i % 1024 == 0 { try Task.checkCancellation() }
                    let first = origins[start]
                    let strandPositions = (0..<(peptide.count * 3)).map { (first + $0) % n }
                    let positions = reverse ? strandPositions.map { n - 1 - $0 } : strandPositions
                    add(positions, reverse: reverse, label: "frame \(reverse ? "−" : "+")\(frame + 1)")
                }
            }
        }
        return try MotifResults.buildCancellable(hits: hits, palindrome: false)
    }
}
