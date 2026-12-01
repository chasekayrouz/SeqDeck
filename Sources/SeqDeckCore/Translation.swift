import Foundation

public struct TranslatedCodon: Equatable, Sendable {
    /// Biological traversal order, including discontinuous and reverse codons.
    public let positions: [Int]
    public let aminoAcid: String
}
public struct FeatureTranslation: Sendable {
    public let source: String?
    public let derived: String?
    public let codons: [TranslatedCodon]
    public let message: String
    public let disagrees: Bool
}
public enum Translation {
    // NCBI T,C,A,G order. Tables 1 and 11 share amino acids, differ in initiation.
    private static let residues = Array("FFLLSSSSYY**CC*WLLLLPPPPHHQQRRRRIIIMTTTTNNKKSSRRVVVVAAAADDEEGGGG")
    private static let complement: [UInt8: UInt8] = Dictionary(uniqueKeysWithValues: zip("ACGTRYSWKMBDHVN".utf8, "TGCAYRSWMKVHDBN".utf8))
    private static let alphabet = Array("TCAG".utf8)
    /// IUPAC nucleotide sets, indexed into the TCAG table order.
    private static let expansions: [UInt8: [Int]] = {
        let sets: [Character: String] = ["T": "T", "C": "C", "A": "A", "G": "G", "R": "AG", "Y": "CT", "S": "CG", "W": "AT",
                                         "K": "GT", "M": "AC", "B": "CGT", "D": "AGT", "H": "ACT", "V": "ACG", "N": "ACGT"]
        var result = [UInt8: [Int]]()
        for (code, bases) in sets { result[code.asciiValue!] = bases.utf8.map { alphabet.firstIndex(of: $0)! } }
        return result
    }()
    /// Standard-table residue (tables 1 and 11 share residues). An ambiguous codon
    /// resolves only when every nucleotide it can represent encodes the same residue.
    /// Every concrete codon an IUPAC triplet can represent, or nil for non-DNA letters.
    static func expandedCodons(_ triplet: [UInt8]) -> [String]? {
        guard triplet.count == 3, let first = expansions[triplet[0]], let second = expansions[triplet[1]], let third = expansions[triplet[2]] else { return nil }
        return first.flatMap { a in second.flatMap { b in third.map { c in String(decoding: [alphabet[a], alphabet[b], alphabet[c]], as: UTF8.self) } } }
    }
    static func isAmbiguous(_ triplet: [UInt8]) -> Bool { triplet.contains { !alphabet.contains($0) } }
    private static let tcagIndex: [UInt8] = {
        var table = [UInt8](repeating: 255, count: 256)
        for (index, base) in alphabet.enumerated() { table[Int(base)] = UInt8(index) }
        return table
    }()
    /// `aminoAcid` without allocating for unambiguous codons (hot scanning loops).
    static func residue(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> Character {
        let x = tcagIndex[Int(a)], y = tcagIndex[Int(b)], z = tcagIndex[Int(c)]
        if x < 4, y < 4, z < 4 { return residues[Int(x) * 16 + Int(y) * 4 + Int(z)] }
        return aminoAcid([a, b, c])
    }
    public static func aminoAcid(_ triplet: [UInt8]) -> Character {
        guard triplet.count == 3, let first = expansions[triplet[0]], let second = expansions[triplet[1]], let third = expansions[triplet[2]] else { return "X" }
        var resolved: Character?
        for a in first { for b in second { for c in third {
            let residue = residues[a * 16 + b * 4 + c]
            if let resolved, resolved != residue { return "X" }
            resolved = residue
        } } }
        return resolved ?? "X"
    }
    /// Three-letter residue names for display; unknown residues remain "Xaa".
    private static let residueNames: [Character: String] = ["A": "Ala", "R": "Arg", "N": "Asn", "D": "Asp", "C": "Cys", "Q": "Gln", "E": "Glu", "G": "Gly", "H": "His", "I": "Ile",
                                          "L": "Leu", "K": "Lys", "M": "Met", "F": "Phe", "P": "Pro", "S": "Ser", "T": "Thr", "W": "Trp", "Y": "Tyr", "V": "Val", "*": "Ter"]
    public static func threeLetter(_ residue: Character) -> String {
        residueNames[residue] ?? "Xaa"
    }
    public static func evaluate(_ feature: SequenceFeature, bases: String) -> FeatureTranslation? {
        guard feature.type == "CDS" else { return nil }
        return evaluate(feature, dna: Array(bases.utf8))
    }
    public static func evaluate(_ feature: SequenceFeature, dna: [UInt8]) -> FeatureTranslation? {
        evaluate(feature, dna: dna, checkCancellation: {})
    }
    /// Display analysis may cancel without changing the synchronous derivation used by writes.
    public static func evaluateCancellable(_ feature: SequenceFeature, dna: [UInt8]) throws -> FeatureTranslation? {
        try evaluate(feature, dna: dna, checkCancellation: { try Task.checkCancellation() })
    }
    private static func evaluate(_ feature: SequenceFeature, dna: [UInt8], checkCancellation: () throws -> Void) rethrows -> FeatureTranslation? {
        try checkCancellation()
        guard feature.type == "CDS" else { return nil }
        let sources = feature.values("translation")
        let source = sources.first
        func unavailable(_ message: String) -> FeatureTranslation {
            FeatureTranslation(source: source, derived: nil, codons: [], message: message, disagrees: false)
        }
        guard feature.location.canTranslate else { return unavailable("Location cannot be translated reliably; source retained.") }
        guard feature.values("transl_except").isEmpty, feature.values("exception").isEmpty,
              !feature.qualifiers.contains(where: { ["ribosomal_slippage", "pseudo", "pseudogene"].contains($0.key) }) else {
            return unavailable("Translation exceptions/pseudogene are preserved; derivation is not supported.")
        }
        guard sources.count <= 1, feature.values("codon_start").count <= 1, feature.values("transl_table").count <= 1 else {
            return unavailable("Multiple translation/frame/code qualifiers require inspection.")
        }
        let table = Int(feature.values("transl_table").first ?? "1") ?? -1
        guard table == 1 || table == 11 else { return unavailable("Genetic code \(table) is preserved but not implemented.") }
        let start = Int(feature.values("codon_start").first ?? "1") ?? -1
        guard (1...3).contains(start) else { return unavailable("Invalid codon_start; source retained.") }
        var positions = [Int](), letters = [UInt8]()
        for segment in feature.location.segments {
            let indices = segment.strand == .forward ? Array(segment.range) : Array(segment.range.reversed())
            for index in indices {
                if positions.count & 0x3FFF == 0 { try checkCancellation() }
                guard dna.indices.contains(index) else { return unavailable("Location exceeds the stored DNA.") }
                positions.append(index)
                letters.append(segment.strand == .forward ? dna[index] : (complement[dna[index]] ?? 78))
            }
        }
        guard positions.count >= start - 1 else { return unavailable("Reading frame exceeds feature length.") }
        let partial = feature.location.partialEnds.start
        var codons = [TranslatedCodon]()
        var ambiguous = [Bool]()
        let starts: Set<String> = table == 11 ? ["TTG", "CTG", "ATT", "ATC", "ATA", "ATG", "GTG"] : ["TTG", "CTG", "ATG"]
        for offset in stride(from: start - 1, to: max(start - 1, letters.count - 2), by: 3) {
            if codons.count & 0xFFF == 0 { try checkCancellation() }
            let triplet = Array(letters[offset..<(offset + 3)])
            var aa = aminoAcid(triplet)
            // Initiation: M when every codon the (possibly ambiguous) triplet represents is a start.
            if offset == 0 && !partial, let options = expandedCodons(triplet), options.allSatisfy(starts.contains) { aa = "M" }
            codons.append(TranslatedCodon(positions: Array(positions[offset..<(offset + 3)]), aminoAcid: String(aa)))
            ambiguous.append(isAmbiguous(triplet))
        }
        let derived = codons.map(\.aminoAcid).joined()
        func comparison(_ value: String) -> [Character] { Array(value.hasSuffix("*") ? String(value.dropLast()) : value) }
        // Earlier releases and other tools write X for every ambiguous codon; an X in the
        // stored value at an ambiguous codon is agreement, not a conflict.
        func agrees(_ stored: String) -> Bool {
            let a = comparison(stored), b = comparison(derived)
            guard a.count == b.count else { return false }
            return zip(a, b).enumerated().allSatisfy { index, pair in pair.0 == pair.1 || (pair.0 == "X" && ambiguous[index]) }
        }
        let mismatch = source.map { !agrees($0) } ?? false
        let tail = (letters.count - start + 1) % 3
        var message = mismatch ? "Stored /translation differs from DNA-derived translation." : (source == nil ? "Derived from DNA (code \(table))." : "Stored /translation agrees with DNA (code \(table)).")
        if partial { message += " Partial location: initiation is not inferred." }
        if tail != 0 { message += " Incomplete terminal codon omitted." }
        return FeatureTranslation(source: source, derived: derived, codons: codons, message: message, disagrees: mismatch)
    }
}

/// Pure layout plan built once per immutable snapshot, never while scrolling.
public struct AnnotatedSequenceLayout: Sendable {
    public struct Track: Sendable {
        public let featureID: String
        public let lane: Int
        public let range: Range<Int>
        public let strand: Strand
    }
    public struct Row: Sendable {
        public let range: Range<Int>
        public let tracks: [Track]
        public let laneCount: Int
        public let y: Double
        public var nucleotideY: Double { y + Double(laneCount) * 36 + 8 }
        public var height: Double { Double(laneCount) * 36 + 34 }
    }
    public let rows: [Row]
    public let translations: [String: FeatureTranslation]
    public let height: Double
    public init(bases: String, features: [SequenceFeature], columns: Int = 60) {
        precondition(columns > 0)
        var translated = [String: FeatureTranslation]()
        for feature in features { if let result = Translation.evaluate(feature, bases: bases) { translated[feature.id] = result } }
        translations = translated
        let count = bases.utf8.count
        var rows = [Row](), y = 0.0
        for start in stride(from: 0, to: count, by: columns) {
            let range = start..<min(start + columns, count)
            var occupied = [[Range<Int>]](), tracks = [Track]()
            for feature in features {
                let spans = feature.location.segments.filter { $0.range.overlaps(range) }
                guard !spans.isEmpty else { continue }
                let clipped = spans.map { max($0.range.lowerBound, range.lowerBound)..<min($0.range.upperBound, range.upperBound) }
                let lane = occupied.firstIndex { used in !used.contains { a in clipped.contains { a.overlaps($0) } } } ?? occupied.count
                if lane == occupied.count { occupied.append([]) }
                occupied[lane].append(contentsOf: clipped)
                for (span, clip) in zip(spans, clipped) { tracks.append(Track(featureID: feature.id, lane: lane, range: clip, strand: span.strand)) }
            }
            let row = Row(range: range, tracks: tracks, laneCount: occupied.count, y: y)
            rows.append(row); y += row.height
        }
        self.rows = rows; height = y + 12
    }
    public func rowIndex(at y: Double) -> Int {
        guard !rows.isEmpty else { return 0 }
        var low = 0, high = rows.count
        while low < high { let mid = (low + high) / 2; if rows[mid].y <= y { low = mid + 1 } else { high = mid } }
        return max(0, low - 1)
    }
}
