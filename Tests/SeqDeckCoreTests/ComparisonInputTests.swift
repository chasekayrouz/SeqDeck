import Foundation
import Testing
@testable import SeqDeckCore

struct ComparisonInputTests {
    let cds = "ATGAAACGTCTGGGCTGGCAGGACTCTTAA"
    let left = "TCAGGCTACC", right = "GTCCATGGAATTCGCATCGATACGT"
    var forward: String { left + cds + right }
    let dna = "ACGATAGCCTGCCGATTGAACCTGAGCAGATCCGCTATAACCAGCGCCACTAGACTTAGAATGAGGCGAGCTACTCACGCGTCCACGGTAGCAGGTAA"

    @Test func pastedRawDNAIgnoresWhitespaceAndKeepsCase() throws {
        let inputs = try ComparisonInput.pasted("  acgt ACGT\n\tnnry\r\n", name: " Clone 4 ")
        #expect(inputs.count == 1)
        #expect(inputs[0].bases == "ACGTACGTNNRY" && inputs[0].name == "Clone 4" && inputs[0].topology == .unknown)
        #expect(inputs[0].source == "Pasted text · record 1" && inputs[0].sha256 == ComparisonInput.checksum(Data("ACGTACGTNNRY".utf8)))
        #expect(try ComparisonInput.pasted("ACGT", name: "  ")[0].name == "Pasted sequence")
    }

    @Test func pastedFASTAAndGenBankKeepRecords() throws {
        let fasta = try ComparisonInput.pasted(">read one\nACGT\nAC\n>read two\nGGCC\n")
        #expect(fasta.map(\.name) == ["read one", "read two"] && fasta.map(\.bases) == ["ACGTAC", "GGCC"])
        #expect(fasta[1].source == "Pasted text · record 2" && fasta[0].sourceSHA256 == fasta[1].sourceSHA256)
        let genbank = "LOCUS       pasted 8 bp DNA circular SYN 01-JAN-2026\nFEATURES             Location/Qualifiers\nORIGIN\n        1 acgtacgt\n//\n"
        let parsed = try ComparisonInput.pasted(genbank)
        #expect(parsed.count == 1 && parsed[0].bases == "ACGTACGT" && parsed[0].topology == .circular)
    }

    @Test func pastedTextFailuresAreExplicit() throws {
        func message(_ text: String) -> String {
            do { _ = try ComparisonInput.pasted(text); return "" } catch { return error.localizedDescription }
        }
        #expect(message("  \n ").contains("Paste a FASTA record"))
        #expect(message("ACGT\nAC-GT").contains("‘-’ on line 2, column 3"))
        #expect(message("ACGU").contains("‘U’ on line 1, column 4"))
        #expect(message("1 acgt").contains("‘1’ on line 1, column 1"))
        #expect(message(">empty\n>next\nACGT").contains("has no sequence"))
        #expect(message(">bad\nACGX").contains("Invalid DNA on line 2"))
        #expect(message(String(repeating: "A", count: 100_001)).contains("at most 100,000"))
        #expect(message((0..<33).map { ">r\($0)\nACGT" }.joined(separator: "\n")).contains("at most 32"))
    }

    @Test func bondRegionsCoverFlankingBases() throws {
        #expect(ComparisonReferenceSpan.region(bond: 0, length: 10, circular: false)?.ranges == [0..<1])
        #expect(ComparisonReferenceSpan.region(bond: 10, length: 10, circular: false)?.ranges == [9..<10])
        #expect(ComparisonReferenceSpan.region(bond: 4, length: 10, circular: false)?.ranges == [3..<5])
        // The circular N|1 bond is flanked by the last base and base 1.
        #expect(ComparisonReferenceSpan.region(bond: 0, length: 10, circular: true)?.ranges == [9..<10, 0..<1])
        #expect(ComparisonReferenceSpan.region(bond: 11, length: 10, circular: false) == nil)
        #expect(ComparisonReferenceSpan.region(bond: 0, length: 0, circular: false) == nil)
    }

    @Test func multipleAlignmentColumnsSelectReferenceBasesOrBonds() throws {
        let reference = ComparisonInput(id: "reference", name: "Expected", bases: dna, topology: .linear)
        let inserted = String(dna.prefix(40)) + "TTT" + String(dna.dropFirst(40))
        let msa = try MultipleAlignment.build(reference: reference, queries: [ComparisonInput(name: "ins", bases: inserted),
                                                                             ComparisonInput(name: "same", bases: dna)], intent: .whole)
        let group = msa.insertionColumns(bond: 40)
        #expect(group.count == 3)
        #expect(msa.referenceRegion(columns: group)?.ranges == [39..<41])
        // A span including insertion columns selects the reference bases it crosses.
        let span = msa.referenceColumns[38]..<(msa.referenceColumns[42] + 1)
        #expect(msa.referenceRegion(columns: span)?.ranges == [38..<43])
        #expect(msa.referenceRegion(columns: msa.referenceColumns[5]..<(msa.referenceColumns[5] + 1))?.ranges == [5..<6])
        #expect(msa.referenceRegion(columns: msa.columns.count..<(msa.columns.count + 2)) == nil)
    }

    @Test func pairwiseColumnsFollowCircularTraversal() throws {
        let reference = ComparisonInput(name: "Plasmid", bases: dna, topology: .circular)
        let n = dna.count
        // A partial read across the origin: last 20 bases then first 20.
        let read = String(dna.suffix(20)) + String(dna.prefix(20))
        let result = try ComparisonEngine.compare(reference: reference, query: ComparisonInput(name: "origin", bases: read), intent: .partial)
        #expect(result.placed && result.differences.isEmpty)
        let region = try #require(result.referenceRegion(columns: result.columns.indices))
        #expect(region.start == n - 20 && region.count == 40 && region.ranges == [(n - 20)..<n, 0..<20])
        #expect(result.referenceText(columns: result.columns.indices) == "\(n - 19)-20")
        #expect(result.queryText(columns: result.columns.indices) == "1-40")
    }

    @Test func differencesTSVIncludesProteinEffects() throws {
        let reference = ComparisonInput(name: "Expected", bases: forward, topology: .linear)
        var bases = Array(forward); bases[16] = "G" // codon 3 CGT→GGT, Arg→Gly
        var read = String(bases)
        read = String(read.prefix(44)) + String(read.dropFirst(45)) // deletes the unique A at 45, outside the CDS
        let comparison = try ComparisonEngine.compare(reference: reference, query: ComparisonInput(name: "Read\t1", bases: read), intent: .whole)
        let feature = SequenceFeature(id: "cds", ordinal: 0, type: "CDS", label: "test CDS", rawLocation: "11..40",
                                      location: try LocationParser.parse("11..40", length: forward.count), qualifiers: [], provenance: "synthetic")
        let translation = try AlignmentConsequences.analyze(comparison, features: [feature])
        let tsv = ComparisonReport.differencesTSV([(comparison, translation)])
        let lines = tsv.split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        #expect(lines[0] == ComparisonReport.header)
        #expect(lines.count == 3 && lines.allSatisfy { $0.count == ComparisonReport.header.count })
        #expect(lines[1] == ["Read 1", "1", "Substitution", "17", "17", "1", "C", "G", "test CDS", "p.Arg3Gly", "Missense", ""])
        #expect(lines[2][2] == "Deletion" && lines[2][6] == "A" && lines[2][7] == "-" && lines[2][8] == "" && lines[2][9] == "")
        let coding = ComparisonReport.differencesTSV([(comparison, translation)], codingOnly: true)
        #expect(coding.split(separator: "\n").count == 2)
        #expect(ComparisonReport.differencesTSV([(comparison, nil)]).contains("\tnot analysed\t"))
    }
}
