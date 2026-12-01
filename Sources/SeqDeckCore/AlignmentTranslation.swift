import Foundation

public enum ProteinConsequenceKind: String, CaseIterable, Sendable {
    case synonymous = "Synonymous", missense = "Missense", nonsense = "Nonsense", stopLoss = "Stop loss", startLoss = "Start loss"
    case inFrameDeletion = "In-frame deletion", inFrameInsertion = "In-frame insertion", frameshift = "Frameshift"
    case unknown = "Unknown", unsupported = "Not assessed"
}

/// One reference codon under the alignment, with the read's codon when determinable.
public struct AlignedCodon: Equatable, Sendable {
    public let number: Int // one-based codon number in the CDS
    /// Biological traversal order, including discontinuous and reverse codons.
    public let referencePositions: [Int]
    public let referenceCodon: String
    public let referenceResidue: Character
    /// Read bases paired with all three positions (biological orientation), with no
    /// insertion inside the codon; otherwise nil.
    public let queryCodon: String?
    /// nil when the codon is not determinable or its ambiguity does not resolve.
    public let queryResidue: Character?
}

public struct CDSAlignmentTranslation: Identifiable, Sendable {
    public let featureID: String
    public let label: String
    public let codons: [AlignedCodon]
    /// Why the CDS has no aligned codons (unsupported code, exception, location).
    public let message: String?
    public var id: String { featureID }
}

/// HGVS-like protein consequence of one discrepancy event in one CDS.
public struct ProteinConsequence: Equatable, Sendable {
    public let differenceID: Int // ComparisonDifference.id
    public let featureID: String
    public let featureLabel: String
    /// One-based number of the first residue named in the notation.
    public let codon: Int?
    /// Biological orientation; in-frame indels show their codon window.
    public let referenceCodon: String?
    public let queryCodon: String?
    /// Three-letter residues (`Translation.threeLetter`; stop is Ter).
    public let referenceResidue: String?
    public let queryResidue: String?
    public let kind: ProteinConsequenceKind
    public let notation: String
    public let note: String?
}

public struct AlignmentTranslation: Sendable {
    public let cds: [CDSAlignmentTranslation]
    public let consequences: [ProteinConsequence]
    public func consequences(for differenceID: Int) -> [ProteinConsequence] { consequences.filter { $0.differenceID == differenceID } }
}

/// Protein consequences of a read's differences from the reference CDS annotations.
///
/// Substitution and ambiguous events use the read's aligned codon when all three bases
/// are paired and no insertion falls inside the codon, so cis changes in one codon
/// combine; otherwise the event alone is applied to the reference codon. Indels are
/// applied alone to the reference CDS. Notation follows HGVS short forms with
/// three-letter residues and `*` for stop: p.Leu12=, p.Arg123Gly, p.Arg123*,
/// p.*123Glnext*?, p.Met1?, p.Lys5del, p.Lys5_Gly6del, p.Lys5_Gly6insAla, p.Lys5dup,
/// p.Lys5_Gly6delinsAla, p.Arg123fs (first changed residue). Deletions and
/// insertions are shifted to the most C-terminal equivalent position. Ambiguity
/// resolves only when every expansion agrees (as in `Translation`); otherwise the
/// consequence is unknown (`p.Arg12?`). Indels touching codon_start offset bases, an
/// incomplete terminal codon, or an exon/CDS boundary are unknown (`p.?`), except
/// that any change to an initiation codon is start loss and to the stop codon stop loss.
public enum AlignmentConsequences {
    public static func analyze(_ alignment: MultipleAlignment, row: Int, features: [SequenceFeature]) throws -> AlignmentTranslation {
        guard row > 0, row <= alignment.comparisons.count else { throw SeqDeckError.message("Choose a query row of the alignment.") }
        return try analyze(alignment.comparisons[row - 1], features: features)
    }

    public static func analyze(_ comparison: SequenceComparison, features: [SequenceFeature]) throws -> AlignmentTranslation {
        let dna = Array(comparison.reference.bases.utf8), n = dna.count, circular = comparison.reference.topology == .circular
        var paired = [UInt8](repeating: 0, count: n), insertionBonds = Set<Int>()
        for column in comparison.columns {
            if let position = column.referencePosition { if let base = column.queryBase { paired[position] = base } }
            else { insertionBonds.insert(column.referenceBoundary) }
        }
        func bond(_ a: Int, _ b: Int) -> Int? {
            if b == a + 1 { return b }
            if a == b + 1 { return a }
            if circular && ((a == n - 1 && b == 0) || (a == 0 && b == n - 1)) { return 0 }
            return nil
        }
        func aligned(_ model: CodingModel, _ k: Int) -> [UInt8]? {
            let s = model.offset + 3 * k
            var codon = [UInt8]()
            for j in s..<(s + 3) {
                let base = paired[model.positions[j]]
                guard base != 0 else { return nil }
                if j > s, let b = bond(model.positions[j - 1], model.positions[j]), insertionBonds.contains(b) { return nil }
                codon.append(model.reverse[j] ? DNAAlphabet.complement(base) : base)
            }
            return codon
        }
        let models = features.filter { $0.type == "CDS" }.map { CodingModel($0, dna: dna) }
        var rows = [CDSAlignmentTranslation]()
        for model in models {
            try Task.checkCancellation()
            let codons = model.message != nil ? [] : model.residues.indices.map { k -> AlignedCodon in
                let s = model.offset + 3 * k, query = aligned(model, k)
                let residue = query.map { model.residue($0, at: k) }
                return AlignedCodon(number: k + 1, referencePositions: Array(model.positions[s..<(s + 3)]), referenceCodon: text(model.letters[s..<(s + 3)]),
                                    referenceResidue: model.residues[k], queryCodon: query.map { text($0[...]) }, queryResidue: residue == "X" ? nil : residue)
            }
            rows.append(CDSAlignmentTranslation(featureID: model.feature.id, label: model.feature.displayLabel, codons: codons, message: model.message))
        }

        var results = [ProteinConsequence]()
        for event in comparison.differences {
            try Task.checkCancellation()
            let columns = comparison.columns[event.columns]
            for model in models {
                var found = [Effect]()
                switch event.kind {
                case .substitution, .ambiguous:
                    let changed = Set(columns.compactMap(\.referencePosition))
                    let hits = changed.compactMap { model.index[$0] }
                    guard !hits.isEmpty else { continue }
                    guard model.message == nil else { found.append(.unsupported(model.message!)); break }
                    let codons = Set(hits.filter(model.framed.contains).map { ($0 - model.offset) / 3 })
                    for k in codons.sorted() {
                        let s = model.offset + 3 * k
                        var query = Array(model.letters[s..<(s + 3)])
                        if let read = aligned(model, k) { query = read } else {
                            for j in 0..<3 where changed.contains(model.positions[s + j]) && paired[model.positions[s + j]] != 0 {
                                let base = paired[model.positions[s + j]]
                                query[j] = model.reverse[s + j] ? DNAAlphabet.complement(base) : base
                            }
                        }
                        found.append(model.codonChange(k, query: query))
                    }
                    if hits.contains(where: { !model.framed.contains($0) }) {
                        found.append(.unknown("Change outside complete codons (codon_start offset or incomplete terminal codon)."))
                    }
                case .deletion:
                    let deleted = columns.compactMap(\.referencePosition), hits = deleted.compactMap { model.index[$0] }
                    guard let lo = hits.min(), let hi = hits.max() else { continue }
                    guard model.message == nil else { found.append(.unsupported(model.message!)); break }
                    let stop = model.residues.last == "*" ? model.offset + 3 * (model.residues.count - 1) : nil
                    if model.initiation && lo < 3 { found.append(.startLoss) }
                    else if let stop, hi >= stop, lo < stop + 3, hits.count != deleted.count || hi - lo + 1 != hits.count {
                        found.append(model.stopLoss(model.residues.count - 1, query: nil))
                    } else if hits.count != deleted.count || hi - lo + 1 != hits.count {
                        found.append(.unknown("Deletion crosses a CDS or exon boundary."))
                    } else if !model.framed.contains(lo) || !model.framed.contains(hi) {
                        found.append(.unknown("Deletion outside complete codons (codon_start offset or incomplete terminal codon)."))
                    } else {
                        var mutated = model.letters
                        mutated.removeSubrange(lo...hi)
                        found.append(model.indel(first: (lo - model.offset) / 3, last: (hi - model.offset) / 3, mutated: mutated,
                                                 change: lo - hi - 1, kind: .inFrameDeletion))
                    }
                case .insertion:
                    let boundary = columns[columns.startIndex].referenceBoundary
                    let left = circular ? (boundary - 1 + n) % n : boundary - 1, right = circular ? boundary % n : boundary
                    let inside = (left >= 0 ? model.index[left] : nil, right < n ? model.index[right] : nil)
                    guard let i = inside.0, let j = inside.1, abs(i - j) == 1 else {
                        // Beside an internal piece end the inserted bases may belong to the CDS or not;
                        // beside the CDS's own first or last base they are outside it.
                        guard [inside.0, inside.1].contains(where: { $0.map { $0 > 0 && $0 < model.positions.count - 1 } ?? false }) else { continue }
                        found.append(model.message.map(Effect.unsupported) ?? .unknown("Insertion at an exon or CDS-piece boundary."))
                        break
                    }
                    guard model.message == nil else { found.append(.unsupported(model.message!)); break }
                    let t = min(i, j), framed = t + 1 - model.offset
                    let inserted = columns.compactMap(\.queryBase)
                    if model.reverse[t] != model.reverse[t + 1] { found.append(.unknown("Insertion between pieces on different strands.")) }
                    else if t < model.offset || t + 1 >= model.framed.upperBound {
                        found.append(.unknown("Insertion outside complete codons (codon_start offset or incomplete terminal codon)."))
                    } else if model.initiation && framed < 3 { found.append(.startLoss) }
                    else {
                        var mutated = model.letters
                        mutated.insert(contentsOf: model.reverse[t] ? DNAAlphabet.reverseComplement(inserted) : inserted, at: t + 1)
                        let a = framed / 3
                        found.append(model.indel(first: a, last: framed % 3 == 0 ? a - 1 : a, mutated: mutated, change: inserted.count, kind: .inFrameInsertion))
                    }
                }
                for effect in found { results.append(effect.consequence(event.id, model.feature)) }
            }
        }
        return AlignmentTranslation(cds: rows, consequences: results)
    }

    static func text(_ bytes: ArraySlice<UInt8>) -> String { String(decoding: bytes, as: UTF8.self) }
    /// Notation residue: three-letter, with `*` for stop.
    static func aa(_ residue: Character) -> String { residue == "*" ? "*" : Translation.threeLetter(residue) }
    static func aa(_ residues: [Character]) -> String { residues.map { aa($0) }.joined() }

    struct Effect {
        var kind: ProteinConsequenceKind
        var notation: String
        var codon: Int? = nil
        var referenceCodon: String? = nil, queryCodon: String? = nil
        var referenceResidues: [Character] = [], queryResidues: [Character] = []
        var note: String? = nil
        static let startLoss = Effect(kind: .startLoss, notation: "p.Met1?", codon: 1, referenceResidues: ["M"],
                                      note: "The initiation codon is altered; the protein consequence is not predicted.")
        static func unknown(_ note: String) -> Effect { Effect(kind: .unknown, notation: "p.?", note: note) }
        static func unsupported(_ note: String) -> Effect { Effect(kind: .unsupported, notation: "p.?", note: note) }
        func consequence(_ id: Int, _ feature: SequenceFeature) -> ProteinConsequence {
            func names(_ residues: [Character]) -> String? { residues.isEmpty ? nil : residues.map { Translation.threeLetter($0) }.joined() }
            return ProteinConsequence(differenceID: id, featureID: feature.id, featureLabel: feature.displayLabel, codon: codon,
                                      referenceCodon: referenceCodon, queryCodon: queryCodon, referenceResidue: names(referenceResidues),
                                      queryResidue: names(queryResidues), kind: kind, notation: notation, note: note)
        }
    }

    /// Reference CDS traversal and translation; mirrors `Translation.evaluate`.
    struct CodingModel {
        let feature: SequenceFeature
        var positions = [Int](), reverse = [Bool](), letters = [UInt8](), index = [Int: Int]()
        var residues = [Character](), offset = 0, eligible = false, initiation = false, starts = Set<String>()
        var message: String?
        var framed: Range<Int> { offset..<(offset + 3 * residues.count) }

        init(_ feature: SequenceFeature, dna: [UInt8]) {
            self.feature = feature
            for segment in feature.location.segments {
                for p in segment.strand == .forward ? Array(segment.range) : Array(segment.range.reversed()) where dna.indices.contains(p) {
                    if index[p] != nil { message = "Overlapping location pieces are not assessed." } else { index[p] = positions.count }
                    positions.append(p); reverse.append(segment.strand == .reverse)
                    letters.append(segment.strand == .forward ? dna[p] : DNAAlphabet.complement(dna[p]))
                }
            }
            let translation = Translation.evaluate(feature, dna: dna)
            guard let translation, translation.derived != nil else { message = translation?.message ?? "Not a CDS."; return }
            guard message == nil else { return }
            let table = Int(feature.values("transl_table").first ?? "1") ?? 1
            starts = table == 11 ? ["TTG", "CTG", "ATT", "ATC", "ATA", "ATG", "GTG"] : ["TTG", "CTG", "ATG"]
            offset = (Int(feature.values("codon_start").first ?? "1") ?? 1) - 1
            residues = translation.codons.map { Character($0.aminoAcid) }
            eligible = offset == 0 && !feature.location.partialEnds.start
            initiation = eligible && letters.count >= 3 && isStart(Array(letters[0..<3]))
        }
        func isStart(_ codon: [UInt8]) -> Bool { Translation.expandedCodons(codon)?.allSatisfy(starts.contains) ?? false }
        /// Translation's rule: codon 1 of a complete 5′ end is Met when every expansion is a start.
        func residue(_ codon: [UInt8], at k: Int) -> Character { k == 0 && eligible && isStart(codon) ? "M" : Translation.aminoAcid(codon) }

        func codonChange(_ k: Int, query: [UInt8]) -> Effect {
            let s = offset + 3 * k, r = residues[k], q = residue(query, at: k), number = k + 1
            var effect = Effect(kind: .missense, notation: "", codon: number, referenceCodon: AlignmentConsequences.text(letters[s..<(s + 3)]),
                                queryCodon: AlignmentConsequences.text(query[...]), referenceResidues: [r], queryResidues: [q])
            if k == 0 && initiation {
                if q == "M" { effect.kind = .synonymous; effect.notation = "p.Met1=" }
                else if q == "X" { effect.kind = .unknown; effect.notation = "p.Met1?"; effect.note = "Ambiguous initiation codon." }
                else { effect.kind = .startLoss; effect.notation = "p.Met1?" }
                return effect
            }
            let ref = AlignmentConsequences.aa(r), read = AlignmentConsequences.aa(q)
            if r == "X" || q == "X" { effect.kind = .unknown; effect.notation = "p.\(ref)\(number)?"; effect.note = "Ambiguity does not resolve to one residue." }
            else if r == q { effect.kind = .synonymous; effect.notation = "p.\(ref)\(number)=" }
            else if r == "*" { return stopLoss(k, query: query) }
            else if q == "*" { effect.kind = .nonsense; effect.notation = "p.\(ref)\(number)*" }
            else { effect.notation = "p.\(ref)\(number)\(read)" }
            return effect
        }
        /// The extension length is not predicted (`ext*?`).
        func stopLoss(_ k: Int, query: [UInt8]?) -> Effect {
            let q = query.map { residue($0, at: k) }, s = offset + 3 * k
            return Effect(kind: .stopLoss, notation: "p.*\(k + 1)\(q.map { AlignmentConsequences.aa($0) } ?? "")ext*?", codon: k + 1,
                          referenceCodon: AlignmentConsequences.text(letters[s..<(s + 3)]), queryCodon: query.map { AlignmentConsequences.text($0[...]) },
                          referenceResidues: ["*"], queryResidues: q.map { [$0] } ?? [])
        }

        /// Reference codons first...last (empty when last < first) changed into `mutated`.
        func indel(first a: Int, last z: Int, mutated: [UInt8], change: Int, kind: ProteinConsequenceKind) -> Effect {
            if change % 3 != 0 {
                // HGVS short form names the first residue that differs in the shifted frame.
                var k = a, q: Character?
                while k < residues.count {
                    let s = offset + 3 * k
                    guard s + 3 <= mutated.count else { q = nil; break }
                    let read = residue(Array(mutated[s..<(s + 3)]), at: k)
                    if read != residues[k] || read == "X" || residues[k] == "X" { q = read; break }
                    k += 1
                }
                guard k < residues.count else { return .unknown("No residue changes within the annotated CDS.") }
                let s = offset + 3 * k, r = residues[k], ref = AlignmentConsequences.aa(r)
                let queryCodon = s + 3 <= mutated.count ? Array(mutated[s..<(s + 3)]) : nil
                var effect = Effect(kind: .frameshift, notation: "p.\(ref)\(k + 1)fs", codon: k + 1, referenceCodon: AlignmentConsequences.text(letters[s..<(s + 3)]),
                                    queryCodon: queryCodon.map { AlignmentConsequences.text($0[...]) }, referenceResidues: [r], queryResidues: q.map { [$0] } ?? [])
                if r == "X" || q == "X" { effect.kind = .unknown; effect.notation = "p.\(ref)\(k + 1)?"; effect.note = "Ambiguity does not resolve to one residue." }
                else if r == "*" { return stopLoss(k, query: queryCodon) }
                else if q == "*" { effect.kind = .nonsense; effect.notation = "p.\(ref)\(k + 1)*" }
                return effect
            }
            let s = offset + 3 * a, e = offset + 3 * (z + 1)
            let before = Array(residues[a..<(z + 1)])
            let after = stride(from: s, to: e + change, by: 3).enumerated().map { i, start in residue(Array(mutated[start..<(start + 3)]), at: a + i) }
            guard !before.contains("X"), !after.contains("X") else { return .unknown("Ambiguity does not resolve to one residue.") }
            var p = 0, x = 0
            while p < before.count && p < after.count && before[p] == after[p] { p += 1 }
            while x < before.count - p && x < after.count - p && before[before.count - 1 - x] == after[after.count - 1 - x] { x += 1 }
            let removed = Array(before[p..<(before.count - x)]), added = Array(after[p..<(after.count - x)]), at = a + p
            var effect = Effect(kind: kind, notation: "", codon: at + 1, referenceCodon: AlignmentConsequences.text(letters[s..<e]),
                                queryCodon: AlignmentConsequences.text(mutated[s..<(e + change)]), referenceResidues: removed, queryResidues: added)
            if let stop = removed.firstIndex(of: "*"), !added.contains("*") {
                let q = stop < added.count ? AlignmentConsequences.aa(added[stop]) : ""
                effect.kind = .stopLoss; effect.codon = at + stop + 1; effect.notation = "p.*\(at + stop + 1)\(q)ext*?"
                return effect
            }
            if added.contains("*") && !removed.contains("*") { effect.kind = .nonsense }
            if let first = removed.first, added.first == "*" {
                effect.notation = "p.\(AlignmentConsequences.aa(first))\(at + 1)*"
            } else if added.isEmpty {
                // Most C-terminal equivalent deletion.
                var start = at, end = at + removed.count
                while end < residues.count && residues[start] == residues[end] && residues[end] != "*" { start += 1; end += 1 }
                effect.codon = start + 1
                effect.notation = "p." + span(start, end - 1) + "del"
            } else if removed.isEmpty {
                // Most C-terminal equivalent insertion; a copy of the preceding residues is a duplication.
                var inserted = added, position = at
                while position < residues.count && residues[position] == inserted[0] && residues[position] != "*" {
                    inserted = Array(inserted.dropFirst()) + [inserted[0]]; position += 1
                }
                effect.queryResidues = inserted
                if position >= inserted.count && Array(residues[(position - inserted.count)..<position]) == inserted {
                    effect.codon = position - inserted.count + 1
                    effect.notation = "p." + span(position - inserted.count, position - 1) + "dup"
                } else if position >= 1 && position < residues.count {
                    effect.codon = position
                    effect.notation = "p.\(AlignmentConsequences.aa(residues[position - 1]))\(position)_\(AlignmentConsequences.aa(residues[position]))\(position + 1)ins\(AlignmentConsequences.aa(inserted))"
                } else { return .unknown("Insertion at the end of the annotated CDS.") }
            } else {
                effect.notation = "p." + span(at, at + removed.count - 1) + "delins" + AlignmentConsequences.aa(added)
            }
            return effect
        }
        private func span(_ first: Int, _ last: Int) -> String {
            let a = "\(AlignmentConsequences.aa(residues[first]))\(first + 1)"
            return first == last ? a : a + "_\(AlignmentConsequences.aa(residues[last]))\(last + 1)"
        }
    }
}
