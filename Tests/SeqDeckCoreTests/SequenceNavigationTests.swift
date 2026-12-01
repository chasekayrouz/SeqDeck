import Testing
@testable import SeqDeckCore

struct SequenceNavigationTests {
    private func region(_ start: Int, _ count: Int, _ length: Int = 5000, circular: Bool = false) -> SequenceSelection {
        SequenceSelection(region: SequenceRegion(start: start, count: count, length: length, circular: circular)!)
    }
    private func hits(_ motif: String, _ dna: String, circular: Bool = false) throws -> MotifResults {
        try MotifSearch.find(DNAAlphabet.normalizeMotif(motif), in: Array(dna.utf8), circular: circular)
    }
    @Test func complementAndInput() throws {
        #expect(String(decoding: "ACGTRYSWKMBDHVN".utf8.map(DNAAlphabet.complement), as: UTF8.self) == "TGCAYRSWMKVHDBN")
        #expect(String(decoding: DNAAlphabet.reverseComplement(Array("AACG".utf8)), as: UTF8.self) == "CGTT")
        #expect(try DNAAlphabet.normalizeMotif(" aCg\n\tT ") == Array("ACGT".utf8))
        for invalid in ["ACGU", "AC-G", ">header\nACGT", "1 ACGT", "AC.G", "é"] {
            #expect(throws: (any Error).self) { try DNAAlphabet.normalizeMotif(invalid) }
        }
    }
    @Test func exactOverlappingBothOrientations() throws {
        let result = try hits("AAA", "AAAAATTTC")
        #expect(result.hits.map(\.region.start) == [0,1,2,5])
        #expect(result.hits.map(\.reverse) == [false,false,false,true])
        #expect(result.coverage == [0..<8])
        #expect(result.contains(7)); #expect(!result.contains(8))
        #expect(try hits("ACGT", "ACGTACGT").hits.count == 2) // palindrome counted once
        #expect(try hits("NN", "AANNCC").hits.map(\.region.start) == [2])
        #expect(try hits("NN", "AAAA").hits.isEmpty)
        #expect(try hits("GGG", "AAAA").hits.isEmpty)
        #expect(try hits("", "AAAA").hits.isEmpty)
        #expect(try hits("AAAAA", "AAAA", circular: true).hits.isEmpty)
    }
    @Test func circularOriginAndFullLap() throws {
        let result = try hits("GTA", "AACCGT", circular: true)
        #expect(result.hits.map(\.region.start) == [4])
        #expect(result.hits[0].region.ranges == [4..<6,0..<1])
        #expect(result.coverage == [0..<1,4..<6])
        #expect(try hits("GTA", "AACCGT").hits.isEmpty)
        #expect(try hits("AAAA", "AAAA", circular: true).hits.map(\.region.start) == [0,1,2,3])
        #expect(try hits("AAAA", "AAAA", circular: true).coverage == [0..<4])
        #expect(try hits("TAC", "AACCGT", circular: true).hits.first?.reverse == true)
    }
    @Test func cycling() {
        #expect(MotifResults.cycle(nil, by: 1, count: 3) == 0)
        #expect(MotifResults.cycle(nil, by: -1, count: 3) == 2)
        #expect(MotifResults.cycle(2, by: 1, count: 3) == 0)
        #expect(MotifResults.cycle(0, by: -1, count: 3) == 2)
        #expect(MotifResults.cycle(0, by: 1, count: 0) == nil)
    }
    @Test func inclusiveExtensionAndStableAnchor() {
        var state = SequenceSelectionState()
        state.select(region(99,1), length: 5000)
        state.select(region(249,1), extending: true, length: 5000)
        #expect(state.selected?.ranges == [99..<250]); #expect(state.selected?.count == 151)
        state.select(region(49,1), extending: true, length: 5000)
        #expect(state.selected?.ranges == [49..<100])
        #expect(state.anchor?.ranges == [99..<100])
        state.clear(); #expect(state.selected == nil); #expect(state.anchor == nil)
    }
    @Test func circularExtensionAndValidation() {
        var state = SequenceSelectionState()
        state.select(region(4949,1), length: 5000)
        state.select(region(49,1), extending: true, circularShortest: true, length: 5000)
        #expect(state.selected?.ranges == [4949..<5000,0..<50]); #expect(state.selected?.count == 101)
        state.select(region(49,1), extending: true, length: 5000)
        #expect(state.selected?.ranges == [49..<4950]); #expect(state.selected?.count == 4901)
        #expect(SequenceRegion(start: 9, count: 2, length: 10, circular: false) == nil)
        #expect(SequenceRegion(start: 0, count: 11, length: 10, circular: true) == nil)
        #expect(SequenceRegion(start: 0, count: 0, length: 10, circular: true) == nil)
        #expect(SequenceRegion(start: 5, count: 10, length: 10, circular: true)?.ranges == [5..<10,0..<5])
    }
    private func feature(_ expression: String) throws -> SequenceFeature {
        SequenceFeature(id: "feature", ordinal: 0, type: "misc_feature", label: "Example", rawLocation: expression,
                        location: try LocationParser.parse(expression, length: 12), qualifiers: [], provenance: "synthetic")
    }
    @Test func featureCopyForwardReverseAndOrigin() throws {
        let dna = Array("AACCGGTTAGCA".utf8)
        for location in ["join(1..2,7..8)", "complement(join(1..2,7..8))"] {
            let selection = SequenceSelection(feature: try feature(location), length: 12, circular: true)
            #expect(selection.ranges == [0..<2,6..<8])
            #expect(selection.copiedBases(dna) == "AATT")
            #expect(selection.region == nil)
        }
        let reverse = SequenceSelection(feature: try feature("complement(2..5)"), length: 12, circular: true)
        #expect(reverse.copiedBases(dna) == "ACCG")
        #expect(reverse.copiedBases(dna, reverse: true) == "CGGT")
        let origin = SequenceSelection(feature: try feature("complement(join(11..12,1..2))"), length: 12, circular: true)
        #expect(origin.ranges == [10..<12,0..<2])
        #expect(origin.copiedBases(dna) == "CAAA")
        #expect(origin.copiedBases(dna, reverse: true) == "TTTG")
        #expect(origin.region?.count == 4)
        for location in ["order(1..2,7..8)", "2^3", "join(1..2,J001:3..4)"] {
            let selection = SequenceSelection(feature: try feature(location), length: 12, circular: false)
            #expect(selection.copyUnavailable != nil); #expect(selection.copiedBases(dna) == nil)
        }
    }
    @Test func featureRangeExtensionIncludesAllEndpoints() throws {
        var state = SequenceSelectionState()
        state.select(SequenceSelection(feature: try feature("1..3"), length: 12, circular: true), length: 12)
        state.select(SequenceSelection(feature: try feature("8..9"), length: 12, circular: true), extending: true, length: 12)
        #expect(state.selected?.ranges == [0..<9])
        state.select(SequenceSelection(feature: try feature("8..9"), length: 12, circular: true), extending: true, circularShortest: true, length: 12)
        #expect(state.selected?.ranges == [7..<12,0..<3])
    }
    @Test func longPastedMotifAndLargeRepeatCoverage() throws {
        let motif = String(repeating: "ACCG", count: 31)
        let result = try hits(motif, "TT" + motif + "AA")
        #expect(result.hits.first?.region.start == 2)
        #expect(result.hits.first?.region.count == 124)
        let repeated = try hits("A", String(repeating: "A", count: 100_000))
        #expect(repeated.hits.count == 100_000); #expect(repeated.coverage == [0..<100_000])
    }
    @Test func shortSearchIndependentOracle() throws {
        // Tiny exhaustive inputs checked by direct substring comparison, independent of KMP.
        for value in 0..<256 {
            let dna = (0..<4).map { Array("ACGT".utf8)[(value >> ($0 * 2)) & 3] }
            for pattern in [Array("A".utf8),Array("AC".utf8),Array("AT".utf8),Array("AAA".utf8),Array("GTAC".utf8)] {
                let reverse = DNAAlphabet.reverseComplement(pattern)
                for circular in [false,true] {
                    var expected = [String]()
                    for start in dna.indices where circular || start + pattern.count <= dna.count {
                        let substring = (0..<pattern.count).map { dna[(start + $0) % dna.count] }
                        if substring == pattern { expected.append("\(start)+") }
                        if pattern != reverse && substring == reverse { expected.append("\(start)-") }
                    }
                    let actual = try MotifSearch.find(pattern,in:dna,circular:circular)
                    #expect(actual.hits.map { "\($0.region.start)\($0.reverse ? "-" : "+")" } == expected)
                    for base in dna.indices {
                        #expect(actual.contains(base) == actual.hits.contains { $0.region.ranges.contains { $0.contains(base) } })
                    }
                }
            }
        }
    }

    @Test func ringAndMotifExtensionKeepFirstBaseAnchor() throws {
        var state = SequenceSelectionState()
        state.select(region(550,1,600),length:600)
        state.updateDrag(region(550,100,600,circular:true),length:600)
        state.select(region(580,1,600),extending:true,circularShortest:true,length:600)
        #expect(state.selected?.ranges == [550..<581])
        state.select(SequenceSelection(region:SequenceRegion(start:100,count:120,length:600,circular:false)!,source:.motif),length:600)
        state.select(region(150,1,600),extending:true,length:600)
        #expect(state.selected?.ranges == [100..<151])
        state.select(SequenceSelection(feature:try feature("complement(2..5)"),length:12,circular:false),length:12)
        state.select(region(2,1,12),extending:true,length:12)
        #expect(state.selected?.ranges == [1..<3])
    }

}
