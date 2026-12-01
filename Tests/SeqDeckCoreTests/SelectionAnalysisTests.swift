import Foundation
import Testing
@testable import SeqDeckCore

/// Inspector readouts: values come only from DNA-derived translation, and every
/// unavailable value says why instead of guessing.
struct SelectionAnalysisTests {
    func cds(_ location: String, length: Int, qualifiers: [FeatureQualifier] = []) throws -> SequenceFeature {
        try AnnotationForms.newFeature(type: "CDS", label: "test", location: location, qualifiers: qualifiers, length: length)
    }
    func protein(_ dna: String, _ location: String, qualifiers: [FeatureQualifier] = []) throws -> ProteinReadout? {
        SelectionAnalysis.protein(try cds(location, length: dna.count, qualifiers: qualifiers), dna: Array(dna.utf8))
    }

    @Test func proteinPropertiesUseTheDerivedTranslation() throws {
        // A stored /translation that disagrees is ignored: values follow the DNA.
        let stored = try AnnotationForms.makeQualifier("translation", "MKKKK")
        let readout = try protein("ATGTGGTACTGTTGCTAA", "1..18", qualifiers: [stored])
        #expect(readout == .available(try #require(ProteinProperties(protein: "MWYCC")), caveats: []))
        if case .available(let value, _)? = readout { #expect(value.extinctionReduced == 6990 && value.extinctionCystines == 7115) }
        // An ambiguous codon that resolves to one residue is not unknown.
        #expect(try protein("ATGGCNTGGTAA", "1..12").map { if case .available = $0 { true } else { false } } == true)
        // Non-CDS features have no protein readout.
        let gene = try AnnotationForms.newFeature(type: "gene", label: "g", location: "1..12", length: 12)
        #expect(SelectionAnalysis.protein(gene, dna: Array("ATGTGGTACTAA".utf8)) == nil)
    }

    @Test func ambiguousCodonsNameTheirReferencePositions() throws {
        #expect(try protein("ATGNNNGCTTAA", "1..12") == .unavailable("Ambiguous codon at bases 4–6 (codon 2); values are unavailable."))
        #expect(try protein("ATGNNNNNNTAA", "1..12") == .unavailable("Ambiguous codon at bases 4–6 (codon 2) and 1 more; values are unavailable."))
        // Reverse strand: reported in reference order.
        #expect(try protein("TTAAGCNNNCAT", "complement(1..12)") == .unavailable("Ambiguous codon at bases 7–9 (codon 2); values are unavailable."))
        // A codon split by a join keeps its separate pieces.
        #expect(try protein("ATGACCCCNNGCTTAA", "join(1..4,9..16)") == .unavailable("Ambiguous codon at bases 4, 9–10 (codon 2); values are unavailable."))
        // Unknown residues after the first stop do not affect the product.
        guard case .available(let value, let caveats)? = try protein("ATGTGGTAANNN", "1..12") else { Issue.record("Expected values"); return }
        #expect(value.length == 2)
        #expect(caveats == ["Internal stop at codon 3 of 4; values describe residues 1–2 only."])
    }

    @Test func unavailableTranslationsSayWhy() throws {
        let code = try AnnotationForms.makeQualifier("transl_table", "2")
        #expect(try protein("ATGTGGTAA", "1..9", qualifiers: [code]) == .unavailable("Translation unavailable: Genetic code 2 is preserved but not implemented."))
        #expect(try protein("TAAGCT", "1..6") == .unavailable("The first codon is a stop codon; there are no residues."))
        #expect(try protein("ATGTGGTAA", "1..2") == .unavailable("No complete codon to translate."))
        guard case .available(_, let caveats)? = try protein("GCTGCTTAA", "<1..9") else { Issue.record("Expected values"); return }
        #expect(caveats == ["Partial CDS; values describe the annotated residues only.", "No Trp or Tyr, so A₂₈₀ is not a reliable measure of concentration."])
    }

    @Test func meltingTemperatureOfSelections() throws {
        let primer = "GGAATTCCAGTACGTAGCAT"
        let dna = Array(("CCCC" + primer + "CCCC").utf8)
        func select(_ start: Int, _ count: Int, length: Int, circular: Bool = false) throws -> SequenceSelection {
            SequenceSelection(region: try #require(SequenceRegion(start: start, count: count, length: length, circular: circular)))
        }
        guard case .celsius(let tm, let palindrome) = SelectionAnalysis.meltingTemperature(try select(4, 20, length: dna.count), dna: dna) else {
            Issue.record("Expected a Tm"); return
        }
        #expect(abs(tm - 52.351535000669) < 0.001 && !palindrome)
        // Self-complementary duplexes are flagged (symmetry correction applies).
        let palindromic = Array("GCGCGCGCGCGC".utf8)
        guard case .celsius(let gc, true) = SelectionAnalysis.meltingTemperature(try select(0, 12, length: 12), dna: palindromic) else {
            Issue.record("Expected a self-complementary Tm"); return
        }
        #expect(abs(gc - 63.265422501570754) < 0.001)
        // A selection across a circular origin reads through it.
        let wrapped = Array((String(primer.suffix(10)) + "TTTTTTTTTT" + String(primer.prefix(10))).utf8)
        #expect(SelectionAnalysis.meltingTemperature(try select(20, 20, length: 30, circular: true), dna: wrapped) == .celsius(tm, selfComplementary: false))
        // Reasons instead of values.
        #expect(SelectionAnalysis.meltingTemperature(try select(4, 7, length: dna.count), dna: dna) == .unavailable("Tm is calculated for 8–60 bp; 7 bp selected."))
        #expect(SelectionAnalysis.meltingTemperature(try select(0, 61, length: 70), dna: Array(String(repeating: "A", count: 70).utf8))
                == .unavailable("Tm is calculated for 8–60 bp; 61 bp selected."))
        let ambiguous = Array("ACGTNACGTACGTRAC".utf8)
        #expect(SelectionAnalysis.meltingTemperature(try select(0, 16, length: 16), dna: ambiguous)
                == .unavailable("Ambiguous base N at 5 and 1 more; Tm needs A, C, G and T only."))
        let pieces = try #require(SequenceSelection(positions: [0, 1, 5], reverse: false, length: 10, circular: false, source: .manual))
        #expect(SelectionAnalysis.meltingTemperature(pieces, dna: Array("ACGTACGTAC".utf8)) == .unavailable("Tm needs one contiguous selection; this one has 2 pieces."))
        let mixed = try AnnotationForms.newFeature(type: "misc_feature", label: "m", location: "join(1..10,complement(20..30))", length: 40)
        let mixedSelection = SequenceSelection(feature: mixed, length: 40, circular: false)
        #expect(SelectionAnalysis.meltingTemperature(mixedSelection, dna: Array(String(repeating: "ACGT", count: 10).utf8)) == .unavailable(try #require(mixedSelection.copyUnavailable)))
    }

    @Test func historicalSnapshotsDisplayButCannotBaseWrites() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckSnapshot-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("p.gb")
        try Data("""
        LOCUS       pSnap 40 bp DNA circular SYN 01-JAN-2026
        DEFINITION  Snapshot test.
        ACCESSION   pSnap
        VERSION     pSnap.1
        FEATURES             Location/Qualifiers
             misc_feature    1..12
                             /label="first"
        ORIGIN
                1 \(String(repeating: "acgt", count: 10))
        //
        """.utf8).write(to: file)
        let r = try Repository(url: dir.appendingPathComponent("library.sqlite"))
        let id = try await r.importSequences(urls: [file], folderID: nil)[0]
        try await r.renameRecord(id: id, name: "pSnap renamed")
        let summaries = try await r.versionSummaries(recordID: id)
        let first = try await r.version(id: summaries[0].id)
        let current = try await r.record(id: id)
        let snapshot = first.displayRecord(placement: current.summary)
        #expect(snapshot.id == id && snapshot.versionID == first.id && snapshot.versionID != current.versionID)
        #expect(snapshot.summary.name == "pSnap" && current.summary.name == "pSnap renamed")
        #expect(snapshot.bases == current.bases && snapshot.summary.length == 40 && snapshot.topology == .circular)
        #expect(snapshot.features == first.content.features && snapshot.summary.featureCount == 1)
        #expect(snapshot.summary.definition == "Snapshot test." && snapshot.summary.modifiedAt == first.createdAt)
        // A snapshot's version is never current, so it cannot authorize a write.
        await #expect(throws: (any Error).self) { try await r.restoreVersion(recordID: id, versionID: first.id, expectedCurrentVersionID: snapshot.versionID) }
        #expect(try await r.versionSummaries(recordID: id).count == 2)
    }
}
