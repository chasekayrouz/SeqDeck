import Foundation
import Testing
@testable import SeqDeckCore

struct ReadingFrameTests {
    func random(_ n: Int) -> [UInt8] {
        let alphabet = Array("ACGTACGTACGTN".utf8)
        return (0..<n).map { _ in alphabet.randomElement()! }
    }

    @Test func framesMatchTranslatingEachStrandFromItsFirstBase() {
        for n in [0, 2, 3, 4, 5, 6, 7, 31, 32, 33, 200] {
            let dna = random(n), reverse = DNAAlphabet.reverseComplement(dna)
            for frame in ReadingFrame.all {
                let strand = frame.reverse ? reverse : dna
                let expected = strand.count >= frame.frame - 1 ? FrameTranslation.translate(Array(strand.dropFirst(frame.frame - 1))) : ""
                // Reference order is reading order on +, reversed on −.
                var codons = frame.codons(dna, touching: 0..<max(n, 1))
                if frame.reverse { codons.reverse() }
                #expect(String(codons.map(\.residue)) == expected, "n=\(n) \(frame.label)")
                for codon in codons {
                    let triplet = codon.positions.map { frame.reverse ? DNAAlphabet.complement(dna[$0]) : dna[$0] }
                    #expect(Translation.aminoAcid(triplet) == codon.residue)
                    #expect(codon.middle == codon.first + (frame.reverse ? -1 : 1) && codon.last == codon.middle + (frame.reverse ? -1 : 1))
                }
            }
        }
    }

    @Test func frameCodonsTouchingARangeAreExactlyThoseSharingABase() {
        let dna = random(97)
        for frame in ReadingFrame.all {
            let all = frame.codons(dna, touching: 0..<97)
            for _ in 0..<60 {
                let a = Int.random(in: 0..<97), b = Int.random(in: (a + 1)...97)
                let expected = all.filter { codon in codon.positions.contains { (a..<b).contains($0) } }
                #expect(frame.codons(dna, touching: a..<b) == expected, "\(frame.label) \(a)..<\(b)")
            }
        }
        // Frame −1 starts at the last base, as ORF frames are numbered.
        let forty = random(40)
        #expect(ReadingFrame(frame: 1, reverse: true)!.codons(forty, touching: 0..<40).last?.first == 39)
        #expect(ReadingFrame(frame: 2, reverse: true)!.codons(forty, touching: 0..<40).last?.first == 38)
        #expect(ReadingFrame(frame: 4, reverse: false) == nil)
        #expect(ReadingFrame.all.map(\.label) == ["+1", "+2", "+3", "−1", "−2", "−3"])
    }

    @Test func selectionTranslationReadsFromTheChosenEnd() throws {
        let dna = Array("ATGGCCAAATTTGGGCCCTAGTT".utf8), n = dna.count
        let selection = SequenceSelection(region: SequenceRegion(start: 0, count: 20, length: n, circular: false)!)
        let forward = try #require(SelectionTranslation(selection, reverse: false))
        #expect(String(forward.codons(dna, touching: 0..<n).map(\.residue)) == FrameTranslation.translate(Array(dna[0..<20])))
        #expect(forward.codonCount == 6)
        let reverse = try #require(SelectionTranslation(selection, reverse: true))
        let read = reverse.codonIndices(touching: 0..<n).compactMap { reverse.codon($0, dna: dna) }
        #expect(String(read.map(\.residue)) == FrameTranslation.translate(DNAAlphabet.reverseComplement(Array(dna[0..<20]))))
        // The reverse reading begins at the selection's last base; the partial codon falls at its start.
        #expect(read.first?.first == 19 && read.last?.last == 2)
        #expect(reverse.codonIndices(touching: 0..<2).isEmpty)
    }

    @Test func selectionTranslationFollowsPiecesAcrossTheOriginAndJoins() throws {
        for _ in 0..<40 {
            let n = Int.random(in: 20...120), dna = random(n)
            let start = Int.random(in: 0..<n), count = Int.random(in: 1...n)
            let region = try #require(SequenceRegion(start: start, count: count, length: n, circular: true))
            let selection = SequenceSelection(region: region)
            let bases = Array(try #require(selection.copiedBases(dna)).utf8)
            for reverse in [false, true] {
                let translation = try #require(SelectionTranslation(selection, reverse: reverse))
                let indices = translation.codonIndices(touching: 0..<n)
                #expect(indices == Array(0..<translation.codonCount))
                let codons = indices.compactMap { translation.codon($0, dna: dna) }
                #expect(String(codons.map(\.residue)) == FrameTranslation.translate(reverse ? DNAAlphabet.reverseComplement(bases) : bases))
                // Every codon reported for a row shares a base with that row, and none is missed.
                let a = Int.random(in: 0..<n), b = Int.random(in: (a + 1)...n)
                let expected = codons.filter { codon in codon.positions.contains { (a..<b).contains($0) } }
                #expect(translation.codons(dna, touching: a..<b) == expected)
            }
        }
        // A joined selection reads its pieces in reference order as one sequence.
        let dna = Array("ATGAAACCCGGGTTTAAAGGGCCCTAA".utf8)
        let joined = try #require(SelectionTranslation(ranges: [0..<4, 10..<15], reverse: false))
        #expect(String(joined.codons(dna, touching: 0..<dna.count).map(\.residue)) == FrameTranslation.translate(Array("ATGAGGTTT".utf8)))
        #expect(joined.codon(1, dna: dna)?.positions == [3, 10, 11])
        let ordered = SequenceSelection(feature: SequenceFeature(id: UUID().uuidString, ordinal: 0, type: "misc_feature", label: "o", rawLocation: "order(1..3,7..9)",
                                                                 location: try LocationParser.parse("order(1..3,7..9)", length: 27), qualifiers: [], provenance: ""),
                                        length: 27, circular: false)
        #expect(SelectionTranslation(ordered, reverse: false) == nil)
    }

    @Test func orfPiecesCodingBasesAndAnnotation() async throws {
        // A reverse-strand ORF across the origin of a circular record, found with a GTG start.
        let body = "GTG" + String(repeating: "GCT", count: 12) + "TAA"
        let rc = String(decoding: DNAAlphabet.reverseComplement(Array(body.utf8)), as: UTF8.self)
        let dna = String(rc.suffix(20)) + String(repeating: "C", count: 30) + String(rc.prefix(rc.count - 20))
        let bytes = Array(dna.utf8), n = bytes.count
        #expect(try ORFFinder.find(bytes, circular: true, minimumCodons: 10, table: 1).allSatisfy { $0.count != body.count || !$0.reverse })
        let orf = try #require(try ORFFinder.find(bytes, circular: true, minimumCodons: 10, table: 11).first { $0.reverse && $0.count == body.count })
        #expect(orf.pieces(length: n).count == 2)
        #expect(orf.pieces(length: n).reduce(0) { $0 + $1.count } == orf.count)
        #expect(String(decoding: orf.codingBases(bytes), as: UTF8.self) == body)
        #expect(FrameTranslation.translate(orf.codingBases(bytes)) == "V" + String(repeating: "A", count: 12) + "*")
        #expect(orf.protein == "M" + String(repeating: "A", count: 12))
        #expect(orf.readingFrame.reverse && orf.readingFrame.frame == orf.frame)
        let bounds = orf.displayBounds(length: n)
        #expect(bounds.first > bounds.last)

        let feature = try ORFAnnotation.feature(orf, label: "  \(ORFAnnotation.defaultLabel(orf)) ", table: 11, length: n, topology: .circular)
        #expect(feature.type == "CDS" && feature.label == "ORF 13 aa" && feature.displayLabel == "ORF 13 aa")
        #expect(feature.rawLocation == (try orf.location(length: n, topology: .circular)))
        #expect(feature.values("codon_start") == ["1"] && feature.values("transl_table") == ["11"])
        #expect(feature.provenance == "Created in SeqDeck from ORF finder")

        // Committing derives /translation with the alternative start as Met, as one undo step.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckORF-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("orf.gb")
        try Data("""
        LOCUS       pORF \(n) bp DNA circular SYN 01-JAN-2026
        DEFINITION  Test.
        ACCESSION   pORF
        VERSION     pORF.1
        FEATURES             Location/Qualifiers
        ORIGIN
                1 \(dna.lowercased())
        //
        """.utf8).write(to: file)
        let repository = try Repository(url: dir.appendingPathComponent("library.sqlite"))
        let id = try await repository.importSequences(urls: [file], folderID: nil)[0]
        let baseline = try await repository.annotationSnapshot(recordID: id)
        try await repository.commitAnnotations(baseline: baseline, features: baseline.record.features + [feature], name: ORFAnnotation.undoName)
        let saved = try #require(try await repository.record(id: id).features.first { $0.id == feature.id })
        #expect(saved.values("translation") == [orf.protein])
        #expect(Translation.evaluate(saved, dna: bytes)?.disagrees == false)
        #expect(try await repository.annotationUndoState(recordID: id).undo == "Annotate ORF")
        // The same ORF under the standard code starts with Val, so its derivation differs.
        let standard = try ORFAnnotation.feature(orf, label: "ORF", table: 1, length: n, topology: .circular)
        #expect(Translation.evaluate(standard, dna: bytes)?.derived?.hasPrefix("V") == true)
        await #expect(throws: (any Error).self) {
            try await repository.commitAnnotations(baseline: try await repository.annotationSnapshot(recordID: id),
                                                   features: try await repository.record(id: id).features + [try ORFAnnotation.feature(orf, label: " ", table: 11, length: n, topology: .circular)], name: "Annotate ORF")
        }
    }
}
