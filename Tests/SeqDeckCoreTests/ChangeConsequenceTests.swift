import Foundation
import Testing
@testable import SeqDeckCore

/// Protein effects of accept-change proposals, each evaluated independently against the reference CDS.
struct ChangeConsequenceTests {
    /// CDS 11..40 (MAPKGFELG*) with AAAA at 19..22, flanked by non-coding DNA.
    static let cds = "ATGGCTCCAAAAGGCTTCGAGCTGGGCTAA"
    static let text = "GCTAGCTCGT" + cds + "CAGTCGTCAGTGCATG"
    let helper = ChangeAggregationTests()

    func features() throws -> [SequenceFeature] {
        try FeatureTransformTests.content(Self.text, .linear, [("CDS", "11..40", [("codon_start", "1")]), ("misc_feature", "41..50", [])]).features
    }

    @Test func eachProposalIsAssessedAloneOnTheReference() throws {
        let ref = helper.reference(Self.text)
        // One read: outside the CDS (base 3), one A of AAAA deleted, base 28 C→A (Phe6Leu), and Ala2 GCT→TGT.
        let read = helper.edited([(2, 3, "A"), (13, 15, "TG"), (18, 19, ""), (27, 28, "A")], in: Self.text)
        let review = try ChangeReview(comparisons: try helper.compare(ref, [("read", read)]))
        #expect(review.proposals.map(\.title) == ["T→A at 3", "GC→TG at 14–15", "Deletion of 1 bp at 19", "C→A at 28"])
        let annotations = try features(), effects = try review.proteinEffects(features: annotations)
        #expect(effects.count == 4 && effects[0].isEmpty)
        // Both bases of the merged substitution share one codon: one combined effect.
        #expect(effects[1].map(\.notation) == ["p.Ala2Cys"] && effects[1][0].kind == .missense)
        // The deletion is applied alone: a frameshift, even though the read also changes codon 6.
        #expect(effects[2].count == 1 && effects[2][0].kind == .frameshift && effects[2][0].notation.hasSuffix("fs"))
        #expect(effects[3].map(\.notation) == ["p.Phe6Leu"] && effects[3][0].featureLabel == annotations[0].displayLabel)
        // No CDS, no effects; and the analysis never changes the review.
        #expect(try review.proteinEffects(features: []).allSatisfy(\.isEmpty))
        #expect(try review.proteinEffects(features: [annotations[1]]).allSatisfy(\.isEmpty))
    }

    @Test func replacementsShowTheirPairedSubstitutionsAndRemainingIndel() throws {
        let ref = helper.reference(Self.text)
        // GAG (Glu7, bases 29..31) replaced by TT in one block of unpaired columns.
        let prefix = String(Self.text.prefix(28)), suffix = String(Self.text.dropFirst(31))
        let read = helper.aligned(ref, prefix + "GAG--" + suffix, prefix + "---TT" + suffix, id: "replacing")
        let review = try ChangeReview(comparisons: [read])
        #expect(review.proposals.map(\.kind) == [.replacement] && review.proposals[0].title == "GAG→TT at 29–31")
        let effects = try review.proteinEffects(features: try features())[0]
        // G→T, A→T in codon 7 (TTG, Leu), then the remaining deleted G alone: a frameshift.
        #expect(effects.map(\.kind) == [.missense, .frameshift] && effects[0].notation == "p.Glu7Leu")
        let (isolated, owners) = ChangeReview.isolated([review.proposals[0]], reference: ref, bases: Array(Self.text.utf8), circular: false)
        #expect(isolated.differences.map(\.kind) == [.substitution, .deletion] && isolated.columns.count == 3 && owners == [0: 0, 2: 0])
    }

    @Test func insertionsUseTheirBondAndCircularFlanks() throws {
        let circle = Self.text, ref = helper.reference(circle, circular: true)
        // An in-frame GGC insertion between codons 5 and 6 (after base 25).
        let read = helper.edited([(25, 25, "GGT")], in: circle)
        let review = try ChangeReview(comparisons: try helper.compare(ref, [("inserting", read)]))
        #expect(review.proposals.count == 1 && review.proposals[0].kind == .insertion)
        let effects = try review.proteinEffects(features: try features())[0]
        #expect(effects.count == 1 && effects[0].kind == .inFrameInsertion && effects[0].notation == "p.Gly5dup")
        // A synthetic insertion at bond n of a circle is drawn at bond 0, as alignments do.
        let n = circle.utf8.count
        let atEnd = ChangeProposal(id: 0, kind: .insertion, range: n..<n, referenceBases: "", replacement: "A", window: n..<n, canonicalized: false,
                                   support: [], opposition: [], differing: [], ambiguous: [], notCovering: [], excludedSupport: [],
                                   ineligibility: [], overlapping: [], incompatible: [], conflict: nil, placementSearchLimited: false,
                                   title: "Insertion of A after \(n)", evidence: "")
        #expect(ChangeReview.isolated([atEnd], reference: ref, bases: Array(circle.utf8), circular: true).0.columns.map(\.referenceBoundary) == [0])
    }

    /// Batching distant proposals into one analysis gives exactly the effects of analyzing each alone,
    /// including changes in a joined CDS (analyzed alone) and changes a few bases apart.
    @Test func batchedEffectsEqualEachProposalAlone() throws {
        var random = Phase3Random(state: 0xEFFEC7)
        let letters = Array("ACGT".utf8)
        for iteration in 0..<6 {
            let n = 1_200
            let dna = String(decoding: (0..<n).map { _ in letters[random.int(0...3)] }, as: UTF8.self)
            let circular = iteration % 2 == 1, ref = helper.reference(dna, circular: circular)
            let annotations = try FeatureTransformTests.content(dna, circular ? .circular : .linear, [
                ("CDS", "31..630", []), ("CDS", "complement(661..1140)", []), ("CDS", "join(200..290,401..520)", []),
            ]).features
            let reads = (0..<3).map { read -> (String, String) in
                var bases = Array(dna.utf8)
                for _ in 0..<14 { let p = random.int(0...(n - 1)); bases[p] = letters[(letters.firstIndex(of: bases[p])! + 1 + random.int(0...2)) % 4] }
                for _ in 0..<2 { bases.remove(at: 40 + random.int(0...(n - 81))) }
                for _ in 0..<2 { bases.insert(letters[random.int(0...3)], at: 40 + random.int(0...(n - 81))) }
                return ("read\(read)", String(decoding: bases, as: UTF8.self))
            }
            let review = try ChangeReview(comparisons: try helper.compare(ref, reads))
            let batched = try review.proteinEffects(features: annotations)
            let alone = try review.proposals.map { proposal -> [ProteinConsequence] in
                guard proposal.range.upperBound <= n else { return [] }
                let (comparison, _) = ChangeReview.isolated([proposal], reference: ref, bases: Array(dna.utf8), circular: circular)
                return try AlignmentConsequences.analyze(comparison, features: annotations).consequences
            }
            #expect(review.proposals.count > 20 && batched.contains { !$0.isEmpty }, "iteration \(iteration)")
            #expect(batched.map { $0.map(\.notation) } == alone.map { $0.map(\.notation) }, "iteration \(iteration)")
            #expect(batched.map { $0.map(\.featureID) } == alone.map { $0.map(\.featureID) }, "iteration \(iteration)")
        }
    }
}
