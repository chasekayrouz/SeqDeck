import Foundation

/// One translated codon for display: its reference bases in reading order (descending on
/// the reverse strand) and the residue. Display only; never stored.
public struct DisplayCodon: Equatable, Sendable {
    public let first: Int
    public let middle: Int
    public let last: Int
    public let residue: Character
    public var positions: [Int] { [first, middle, last] }
}

/// One of the six reading frames, numbered as `ORFFinder` reports them: 1–3 counted from
/// the first base of the strand that is read, so frame −1 begins at the last reference base.
public struct ReadingFrame: Hashable, Sendable, Identifiable {
    public let frame: Int
    public let reverse: Bool
    public init?(frame: Int, reverse: Bool) {
        guard (1...3).contains(frame) else { return nil }
        self.frame = frame; self.reverse = reverse
    }
    /// +1, +2, +3, −1, −2, −3.
    public static let all: [ReadingFrame] = [false, true].flatMap { reverse in (1...3).map { ReadingFrame(frame: $0, reverse: reverse)! } }
    public var id: String { label }
    /// "+1" … "−3", written with a true minus sign.
    public var label: String { (reverse ? "−" : "+") + String(frame) }
    /// Complete codons start (at their lowest reference base) at `phase + 3k`, up to `lastStart`.
    func phase(length: Int) -> Int { reverse ? ((length - frame - 2) % 3 + 3) % 3 : frame - 1 }
    func lastStart(length: Int) -> Int { reverse ? length - frame - 2 : length - 3 }
    /// Codons wholly inside the sequence that share a base with `range`, in reference order.
    /// The sequence is read linearly; on circular DNA a codon across the origin is not shown.
    public func codons(_ dna: [UInt8], touching range: Range<Int>) -> [DisplayCodon] {
        guard !range.isEmpty else { return [] }
        let n = dna.count, phase = phase(length: n), last = min(lastStart(length: n), range.upperBound - 1)
        var low = max(0, range.lowerBound - 2)
        low += ((phase - low) % 3 + 3) % 3
        guard low <= last else { return [] }
        var result = [DisplayCodon]()
        result.reserveCapacity((last - low) / 3 + 1)
        for start in stride(from: low, through: last, by: 3) {
            if reverse {
                let residue = Translation.residue(DNAAlphabet.complement(dna[start + 2]), DNAAlphabet.complement(dna[start + 1]), DNAAlphabet.complement(dna[start]))
                result.append(DisplayCodon(first: start + 2, middle: start + 1, last: start, residue: residue))
            } else {
                result.append(DisplayCodon(first: start, middle: start + 1, last: start + 2, residue: Translation.residue(dna[start], dna[start + 1], dna[start + 2])))
            }
        }
        return result
    }
}

/// The translation of selected bases read 5′→3′ on one strand: forward from the selection's
/// first base, or on the reverse strand from its last. Pieces (a join, or a circular region
/// across the origin) are read as one sequence in reference order; a trailing partial codon
/// is not translated. Display only.
public struct SelectionTranslation: Equatable, Sendable {
    public let ranges: [Range<Int>]
    public let reverse: Bool
    public let baseCount: Int
    /// Reading offset of each piece's first reference base on the forward strand.
    private let offsets: [Int]
    public var codonCount: Int { baseCount / 3 }
    public init?(ranges: [Range<Int>], reverse: Bool) {
        guard !ranges.isEmpty, ranges.allSatisfy({ !$0.isEmpty && $0.lowerBound >= 0 }) else { return nil }
        var offsets = [Int](), total = 0
        for range in ranges { offsets.append(total); total += range.count }
        self.ranges = ranges; self.reverse = reverse; self.offsets = offsets; baseCount = total
    }
    /// Nil when the selection has no single known reading (order, unresolved or mixed-strand pieces).
    public init?(_ selection: SequenceSelection, reverse: Bool) {
        guard selection.copyUnavailable == nil else { return nil }
        self.init(ranges: selection.ranges, reverse: reverse)
    }
    /// Reference base at a zero-based offset along the read strand.
    func position(_ offset: Int) -> Int {
        let forward = reverse ? baseCount - 1 - offset : offset
        var low = 0, high = offsets.count
        while low < high { let mid = (low + high) / 2; if offsets[mid] <= forward { low = mid + 1 } else { high = mid } }
        let piece = low - 1
        return ranges[piece].lowerBound + forward - offsets[piece]
    }
    public func codon(_ index: Int, dna: [UInt8]) -> DisplayCodon? {
        guard index >= 0, index < codonCount else { return nil }
        let a = position(3 * index), b = position(3 * index + 1), c = position(3 * index + 2)
        guard a < dna.count, b < dna.count, c < dna.count else { return nil }
        let residue = reverse
            ? Translation.residue(DNAAlphabet.complement(dna[a]), DNAAlphabet.complement(dna[b]), DNAAlphabet.complement(dna[c]))
            : Translation.residue(dna[a], dna[b], dna[c])
        return DisplayCodon(first: a, middle: b, last: c, residue: residue)
    }
    /// Zero-based codon numbers with at least one base in `range`, ascending.
    public func codonIndices(touching range: Range<Int>) -> [Int] {
        var spans = [ClosedRange<Int>]()
        for (piece, span) in ranges.enumerated() {
            let lo = max(span.lowerBound, range.lowerBound), hi = min(span.upperBound, range.upperBound)
            guard lo < hi else { continue }
            let a = offsets[piece] + lo - span.lowerBound, b = offsets[piece] + hi - 1 - span.lowerBound
            let (first, last) = reverse ? (baseCount - 1 - b, baseCount - 1 - a) : (a, b)
            let upper = min(last / 3, codonCount - 1)
            if first / 3 <= upper { spans.append(first / 3...upper) }
        }
        spans.sort { $0.lowerBound < $1.lowerBound }
        var result = [Int]()
        for span in spans {
            let from = max(span.lowerBound, (result.last ?? -1) + 1)
            if from <= span.upperBound { result.append(contentsOf: from...span.upperBound) }
        }
        return result
    }
    public func codons(_ dna: [UInt8], touching range: Range<Int>) -> [DisplayCodon] {
        codonIndices(touching: range).compactMap { codon($0, dna: dna) }
    }
}

extension OpenReadingFrame {
    /// Reference spans in reference order: one, or two when the ORF crosses a circular origin.
    public func pieces(length: Int) -> [Range<Int>] {
        start + count <= length ? [start..<(start + count)] : [start..<length, 0..<(start + count - length)]
    }
    public var readingFrame: ReadingFrame { ReadingFrame(frame: frame, reverse: reverse)! }
    /// Coding-strand DNA read 5′→3′, from the start codon through the stop codon.
    public func codingBases(_ dna: [UInt8]) -> [UInt8] {
        let bases = pieces(length: dna.count).flatMap { dna[$0] }
        return reverse ? DNAAlphabet.reverseComplement(bases) : bases
    }
    /// One-based inclusive first and last reference bases ("first" may exceed "last" across an origin).
    public func displayBounds(length: Int) -> (first: Int, last: Int) { (start + 1, (start + count - 1) % length + 1) }
}

/// "Annotate ORF as CDS": one new CDS that records the frame and genetic code it was found with.
/// The repository derives its /translation from the stored DNA when it is committed.
public enum ORFAnnotation {
    public static let provenance = "Created in SeqDeck from ORF finder"
    public static let undoName = "Annotate ORF"
    public static func defaultLabel(_ orf: OpenReadingFrame) -> String { "ORF \(orf.aminoAcids) aa" }
    public static func feature(_ orf: OpenReadingFrame, label: String, table: Int, length: Int, topology: Topology) throws -> SequenceFeature {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return try AnnotationForms.newFeature(type: "CDS", label: name, location: orf.location(length: length, topology: topology),
            qualifiers: [AnnotationForms.makeQualifier("label", name), AnnotationForms.makeQualifier("codon_start", "1"),
                         AnnotationForms.makeQualifier("transl_table", String(table))],
            provenance: provenance, length: length)
    }
}
