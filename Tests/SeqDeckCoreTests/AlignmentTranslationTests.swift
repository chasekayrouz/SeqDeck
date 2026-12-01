import Foundation
import Testing
@testable import SeqDeckCore

struct AlignmentTranslationTests {
    // Codons 1–10: ATG AAA CGT CTG GGC TGG CAG GAC TCT TAA = Met Lys Arg Leu Gly Trp Gln Asp Ser Ter.
    // With 10 flanking bases, codon k starts at reference position 10 + 3(k − 1).
    let cds = "ATGAAACGTCTGGGCTGGCAGGACTCTTAA"
    let left = "TCAGGCTACC", right = "GTCCATGGAATTCGCATCGATACGT"
    var forward: String { left + cds + right }

    func feature(_ location: String, length: Int, _ qualifiers: [(String, String)] = []) throws -> SequenceFeature {
        SequenceFeature(id: "cds", ordinal: 0, type: "CDS", label: "test CDS", rawLocation: location, location: try LocationParser.parse(location, length: length),
                        qualifiers: qualifiers.map { FeatureQualifier(key: $0.0, value: $0.1, raw: "/\($0.0)=\($0.1)") }, provenance: "synthetic")
    }
    func mutate(_ text: String, _ position: Int, _ base: Character) -> String { var bases = Array(text); bases[position] = base; return String(bases) }
    func insert(_ bases: String, at bond: Int, into text: String) -> String { String(text.prefix(bond)) + bases + String(text.dropFirst(bond)) }
    func delete(_ range: Range<Int>, from text: String) -> String { String(text.prefix(range.lowerBound)) + String(text.dropFirst(range.upperBound)) }
    func analyze(_ query: String, reference: String? = nil, location: String = "11..40", _ qualifiers: [(String, String)] = []) throws -> AlignmentTranslation {
        let reference = reference ?? forward
        let comparison = try ComparisonEngine.compare(reference: ComparisonInput(name: "Expected", bases: reference, topology: .linear),
                                                      query: ComparisonInput(name: "Read", bases: query), intent: .whole)
        return try AlignmentConsequences.analyze(comparison, features: [feature(location, length: reference.count, qualifiers)])
    }
    func only(_ query: String, reference: String? = nil, location: String = "11..40", _ qualifiers: [(String, String)] = []) throws -> ProteinConsequence {
        let result = try analyze(query, reference: reference, location: location, qualifiers)
        #expect(result.consequences.count == 1, "\(result.consequences.map(\.notation))")
        return try #require(result.consequences.first)
    }

    @Test func codonChangeKinds() throws {
        // Codon 4 CTG→CTA, Leu→Leu.
        let synonymous = try only(mutate(forward, 21, "A"))
        #expect(synonymous.kind == .synonymous && synonymous.notation == "p.Leu4=" && synonymous.codon == 4)
        #expect(synonymous.referenceCodon == "CTG" && synonymous.queryCodon == "CTA" && synonymous.referenceResidue == "Leu" && synonymous.queryResidue == "Leu")
        #expect(synonymous.featureID == "cds" && synonymous.featureLabel == "test CDS")
        // Codon 3 CGT→GGT, Arg→Gly.
        let missense = try only(mutate(forward, 16, "G"))
        #expect(missense.kind == .missense && missense.notation == "p.Arg3Gly")
        // Codon 6 TGG→TAG, Trp→stop.
        let nonsense = try only(mutate(forward, 26, "A"))
        #expect(nonsense.kind == .nonsense && nonsense.notation == "p.Trp6*" && nonsense.queryResidue == "Ter")
        // Codon 10 TAA→CAA, stop→Gln; the extension is not predicted.
        let stopLoss = try only(mutate(forward, 37, "C"))
        #expect(stopLoss.kind == .stopLoss && stopLoss.notation == "p.*10Glnext*?")
        // Codon 10 TAA→TAG keeps the stop.
        #expect(try only(mutate(forward, 39, "G")).notation == "p.*10=")
        // Codon 1 ATG→ACG: not an initiation codon in table 1.
        let startLoss = try only(mutate(forward, 11, "C"))
        #expect(startLoss.kind == .startLoss && startLoss.notation == "p.Met1?" && startLoss.codon == 1)
        // ATG→GTG: table 11 initiates at GTG (Met retained); table 1 does not.
        #expect(try only(mutate(forward, 10, "G"), [("transl_table", "11")]).notation == "p.Met1=")
        #expect(try only(mutate(forward, 10, "G")).kind == .startLoss)
        // Two events in codon 3 (CGT→GGA) are on one read, so both report the combined codon.
        let combined = try analyze(mutate(mutate(forward, 16, "G"), 18, "A"))
        #expect(combined.consequences.map(\.notation) == ["p.Arg3Gly", "p.Arg3Gly"] && combined.consequences.allSatisfy { $0.queryCodon == "GGA" })
        #expect(combined.cds[0].codons[2].queryCodon == "GGA" && combined.cds[0].codons[2].queryResidue == "G")
    }

    @Test func insertionsDeletionsAndFrameshifts() throws {
        // Remove AAACGT (codons 2–3): Met-Leu-…, Lys2 and Arg3 deleted.
        let deletion = try only(delete(13..<19, from: forward))
        #expect(deletion.kind == .inFrameDeletion && deletion.notation == "p.Lys2_Arg3del" && deletion.codon == 2)
        #expect(deletion.referenceResidue == "LysArg" && deletion.queryResidue == nil)
        // Insert GCA between codons 2 and 3: Lys2-Ala-Arg3.
        let insertion = try only(insert("GCA", at: 16, into: forward))
        #expect(insertion.kind == .inFrameInsertion && insertion.notation == "p.Lys2_Arg3insAla" && insertion.queryResidue == "Ala")
        // Another AAA after codon 2 repeats Lys2; HGVS names that a duplication.
        #expect(try only(insert("AAA", at: 16, into: forward)).notation == "p.Lys2dup")
        // Remove AAC across codons 2|3: AAA CGT → AGT, Lys-Arg → Ser.
        let delins = try only(delete(14..<17, from: forward))
        #expect(delins.kind == .inFrameDeletion && delins.notation == "p.Lys2_Arg3delinsSer")
        // Drop one G of codon 5 (GGC→GCT): the first changed residue is Gly5.
        let frameshift = try only(delete(22..<23, from: forward))
        #expect(frameshift.kind == .frameshift && frameshift.notation == "p.Gly5fs" && frameshift.codon == 5)
        // Insert A inside codon 6 (TGG→TAG…): a frameshift whose first changed codon is a stop is nonsense.
        let early = try only(insert("A", at: 26, into: forward))
        #expect(early.kind == .nonsense && early.notation == "p.Trp6*")
        // Any indel in the initiation codon is start loss.
        #expect(try only(delete(11..<12, from: forward)).notation == "p.Met1?")
    }

    @Test func ambiguityIsNeverGuessed() throws {
        // Codon 3 CGT→CNT may be His, Pro, Arg or Leu.
        let unknown = try only(mutate(forward, 17, "N"))
        #expect(unknown.kind == .unknown && unknown.notation == "p.Arg3?" && unknown.queryCodon == "CNT" && unknown.queryResidue == "Xaa")
        // Codon 4 CTG→CTN is Leu for every expansion.
        let resolved = try analyze(mutate(forward, 21, "N"))
        #expect(resolved.consequences.map(\.notation) == ["p.Leu4="])
        #expect(resolved.cds[0].codons[3].queryCodon == "CTN" && resolved.cds[0].codons[3].queryResidue == "L")
        let row = try analyze(mutate(forward, 17, "N")).cds[0].codons[2]
        #expect(row.queryCodon == "CNT" && row.queryResidue == nil && row.referenceResidue == "R")
    }

    @Test func differencesOutsideCDSHaveNoConsequence() throws {
        for query in [mutate(forward, 3, "A"), insert("CC", at: 40, into: forward), insert("TT", at: 10, into: forward)] {
            let result = try analyze(query)
            let comparison = try ComparisonEngine.compare(reference: ComparisonInput(name: "Expected", bases: forward, topology: .linear),
                                                          query: ComparisonInput(name: "Read", bases: query), intent: .whole)
            #expect(comparison.differences.count == 1 && result.consequences.isEmpty)
            #expect(result.cds[0].codons.count == 10 && result.cds[0].codons.allSatisfy { $0.queryResidue == $0.referenceResidue })
        }
    }

    @Test func reverseStrandCDS() throws {
        // The same CDS on the bottom strand: biological index i sits at reference 39 − i.
        let reference = left + ComparisonEngine.reverseComplement(cds) + right
        let location = "complement(11..40)"
        let rows = try analyze(reference, reference: reference, location: location).cds[0].codons
        #expect(rows[0].referencePositions == [39, 38, 37] && rows[0].referenceCodon == "ATG" && rows.map(\.referenceResidue) == Array("MKRLGWQDS*"))
        // Codon 3's first base (index 6) is reference 33: G (C on the coding strand) → C (G).
        #expect(try only(mutate(reference, 33, "C"), reference: reference, location: location).notation == "p.Arg3Gly")
        // TGC on the top strand at bond 34 is GCA between codons 2 and 3 of the CDS.
        #expect(try only(insert("TGC", at: 34, into: reference), reference: reference, location: location).notation == "p.Lys2_Arg3insAla")
        // Deleting reference 35–37 (TTT, coding AAA = codon 2).
        #expect(try only(delete(34..<37, from: reference), reference: reference, location: location).notation == "p.Lys2del")
    }

    @Test func codonSplitAcrossJoin() throws {
        // Exon 1 ATGAA (10–14), intron 15–26, exon 2 ACGTCTG… from 27: codon 2 is A A | A.
        let reference = left + "ATGAA" + "GTAAGTCCTTAG" + "ACGTCTGGGCTGGCAGGACTCTTAA" + right
        let location = "join(11..15,28..52)"
        let rows = try analyze(reference, reference: reference, location: location).cds[0].codons
        #expect(rows.count == 10 && rows[1].referencePositions == [13, 14, 27] && rows[1].referenceCodon == "AAA")
        // AAA→AAC across the junction: Lys2Asn.
        let split = try only(mutate(reference, 27, "C"), reference: reference, location: location)
        #expect(split.notation == "p.Lys2Asn" && split.referenceCodon == "AAA" && split.queryCodon == "AAC")
        // An intronic change has no protein consequence.
        #expect(try analyze(mutate(reference, 20, "A"), reference: reference, location: location).consequences.isEmpty)
    }

    @Test func codonStartOffsets() throws {
        // codon_start=2 over 10..40 and codon_start=3 over 9..40 keep the same codon numbering.
        for (location, start, offsetBase) in [("10..40", "2", 9), ("9..40", "3", 8)] {
            let qualifiers = [("codon_start", start)]
            #expect(try only(mutate(forward, 16, "G"), location: location, qualifiers).notation == "p.Arg3Gly")
            // No initiation is inferred for an offset frame: ATG→ACG is an ordinary missense change.
            let first = try only(mutate(forward, 11, "C"), location: location, qualifiers)
            #expect(first.kind == .missense && first.notation == "p.Met1Thr")
            // Offset bases belong to an upstream codon outside the annotation.
            let offset = try only(mutate(forward, offsetBase, "A"), location: location, qualifiers)
            #expect(offset.kind == .unknown && offset.notation == "p.?")
        }
        #expect(try analyze(mutate(forward, 9, "A")).consequences.isEmpty)
    }

    @Test func unsupportedCodesAreRefused() throws {
        let result = try analyze(mutate(forward, 16, "G"), [("transl_table", "4")])
        #expect(result.cds[0].codons.isEmpty && result.cds[0].message?.contains("Genetic code 4") == true)
        #expect(result.consequences.count == 1 && result.consequences[0].kind == .unsupported && result.consequences[0].codon == nil)
    }

    @Test func multipleAlignmentRowsShareThePairwiseResult() throws {
        let reference = ComparisonInput(name: "Expected", bases: forward, topology: .linear)
        let queries = [ComparisonInput(name: "a", bases: mutate(forward, 16, "G")), ComparisonInput(name: "b", bases: delete(22..<23, from: forward))]
        let msa = try MultipleAlignment.build(reference: reference, queries: queries, intent: .whole)
        let features = [try feature("11..40", length: forward.count)]
        for row in 1...2 {
            let fromRow = try AlignmentConsequences.analyze(msa, row: row, features: features)
            #expect(fromRow.consequences == (try AlignmentConsequences.analyze(msa.comparisons[row - 1], features: features)).consequences)
        }
        #expect(try AlignmentConsequences.analyze(msa, row: 2, features: features).consequences.map(\.notation) == ["p.Gly5fs"])
        #expect(throws: (any Error).self) { try AlignmentConsequences.analyze(msa, row: 0, features: features) }
    }
}
