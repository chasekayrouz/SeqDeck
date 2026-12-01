import Foundation
import Testing
@testable import SeqDeckCore

struct MultipleAlignmentTests {
    let dna = "ACGATAGCCTGCCGATTGAACCTGAGCAGATCCGCTATAACCAGCGCCACTAGACTTAGAATGAGGCGAGCTACTCACGCGTCCACGGTAGCAGGTAA"
    func reference(_ bases: String? = nil, circular: Bool = false) -> ComparisonInput {
        ComparisonInput(id: "reference", name: "Expected", bases: bases ?? dna, topology: circular ? .circular : .linear)
    }
    func insert(_ bases: String, at bond: Int, into text: String? = nil) -> String {
        let text = text ?? dna
        return String(text.prefix(bond)) + bases + String(text.dropFirst(bond))
    }
    func text(_ cells: [UInt8]) -> String { String(decoding: cells, as: UTF8.self) }
    /// Every placed row holds exactly its oriented bases, each at its original position.
    func invariants(_ msa: MultipleAlignment) {
        let total = msa.columns.count, n = msa.reference.bases.utf8.count
        #expect(msa.rows.allSatisfy { $0.bases.count == total && $0.positions.count == total })
        #expect(text(msa.rows[0].bases.filter { $0 != MultipleAlignment.gap }) == msa.reference.bases)
        #expect(msa.referenceColumns.count == n)
        for (position, column) in msa.referenceColumns.enumerated() {
            #expect(msa.columns[column].referencePosition == position && msa.rows[0].position(at: column) == position)
        }
        #expect(msa.columns.filter(\.isInsertion).count == total - n)
        for (row, comparison) in zip(msa.rows.dropFirst(), msa.comparisons) where comparison.placed {
            let query = Array(comparison.query.bases.utf8), reverse = comparison.orientation == .reverse
            let oriented = reverse ? Array(ComparisonEngine.reverseComplement(comparison.query.bases).utf8) : query
            let filled = row.bases.indices.filter { row.bases[$0] != MultipleAlignment.gap && row.bases[$0] != MultipleAlignment.outside }
            #expect(filled.allSatisfy { row.position(at: $0) != nil } && row.positions.filter { $0 >= 0 }.count == query.count)
            let kept = filled.map { row.bases[$0] }
            for column in filled {
                let position = row.position(at: column)!
                #expect(row.bases[column] == (reverse ? DNAAlphabet.complement(query[position]) : query[position]))
            }
            // Removing gap columns reproduces the oriented read; a circular row starts at the origin.
            guard let first = filled.first else { Issue.record("Placed row without bases"); continue }
            let start = reverse ? query.count - 1 - row.position(at: first)! : row.position(at: first)!
            #expect(Array(kept[(kept.count - start)...] + kept[..<(kept.count - start)]) == oriented)
            if msa.reference.topology != .circular { #expect(kept == oriented) }
        }
    }

    @Test func overlappingInsertionsAtOneBond() throws {
        let queries = [ComparisonInput(id: "gg", name: "GG", bases: insert("GG", at: 40)),
                       ComparisonInput(id: "tttt", name: "TTTT", bases: insert("TTTT", at: 40)),
                       ComparisonInput(id: "plain", name: "Plain", bases: dna)]
        let msa = try MultipleAlignment.build(reference: reference(), queries: queries, intent: .whole)
        invariants(msa)
        // The longest insertion sets the width; shorter ones are left-aligned and padded.
        let group = msa.insertionColumns(bond: 40)
        #expect(group.count == 4 && msa.columns.count == dna.count + 4)
        #expect(group.lowerBound == msa.referenceColumns[39] + 1 && group.upperBound == msa.referenceColumns[40])
        #expect(text(group.map { msa.rows[1].bases[$0] }) == "GG--")
        #expect(text(group.map { msa.rows[2].bases[$0] }) == "TTTT")
        #expect(text(group.map { msa.rows[3].bases[$0] }) == "----")
        #expect(text(group.map { msa.rows[0].bases[$0] }) == "----")
        #expect(group.map { msa.columns[$0].insertionOffset } == [0, 1, 2, 3])
        #expect(group.allSatisfy { msa.columns[$0].referenceBoundary == 40 && msa.columns[$0].depth == 3 })
        #expect(msa.columns[group.lowerBound].insertions == 2 && msa.columns[group.lowerBound].consensus == nil) // G, T, gap tie
        #expect(msa.columns[group.upperBound - 1].insertions == 1 && msa.columns[group.upperBound - 1].consensus == MultipleAlignment.gap)
        let column = msa.columns[msa.referenceColumns[10]]
        #expect(column.depth == 3 && column.exact == 3 && column.consensus == Array(dna.utf8)[10])
        let difference = try #require(msa.rows[1].differences.first)
        #expect(msa.rows[1].differences.count == 1 && difference.kind == .insertion)
        #expect(difference.referenceBoundary == 40 && difference.referenceLength == 0 && difference.columns == [group.lowerBound, group.lowerBound + 1])
        #expect(msa.rows[2].differences[0].columns == Array(group) && msa.rows[3].differences.isEmpty)
    }

    @Test func reverseComplementQuery() throws {
        var bases = Array(dna); bases[50] = bases[50] == "A" ? "C" : "A"
        let deleted = String(dna.prefix(70)) + String(dna.dropFirst(73))
        let queries = [ComparisonInput(id: "reverse", name: "Reverse", bases: ComparisonEngine.reverseComplement(String(bases))),
                       ComparisonInput(id: "deleted", name: "Deleted", bases: deleted)]
        let msa = try MultipleAlignment.build(reference: reference(), queries: queries, intent: .whole)
        invariants(msa)
        let row = msa.rows[1]
        #expect(row.orientation == .reverse && msa.columns.count == dna.count)
        #expect(row.position(at: msa.referenceColumns[50]) == dna.count - 1 - 50)
        #expect(row.position(at: msa.referenceColumns[0]) == dna.count - 1)
        let substitution = try #require(row.differences.first)
        #expect(substitution.kind == .substitution && substitution.referenceBoundary == 50 && substitution.referenceLength == 1)
        #expect(substitution.columns == [msa.referenceColumns[50]] && msa.columns[msa.referenceColumns[50]].substitutions == 1)
        let deletion = try #require(msa.rows[2].differences.first)
        #expect(deletion.kind == .deletion && deletion.referenceLength == 3)
        #expect(deletion.columns.allSatisfy { msa.rows[2].bases[$0] == MultipleAlignment.gap && msa.columns[$0].deletions == 1 })
    }

    @Test func circularReferenceAndOriginCrossingRead() throws {
        let origin = ComparisonInput(id: "origin", name: "Origin read", bases: String(dna.suffix(25)) + "CC" + String(dna.prefix(25)))
        var rotated = Array(String(dna.dropFirst(30)) + String(dna.prefix(30))); rotated[10] = rotated[10] == "A" ? "C" : "A"
        let whole = ComparisonInput(id: "whole", name: "Whole", bases: ComparisonEngine.reverseComplement(String(rotated)))
        let msa = try MultipleAlignment.build(reference: reference(circular: true), queries: [origin], intent: .partial)
        let both = try MultipleAlignment(merging: msa.comparisons + [try ComparisonEngine.compare(reference: reference(circular: true), query: whole, intent: .whole)])
        for alignment in [msa, both] { invariants(alignment) }
        // The origin insertion opens the alignment, before base 1 (bond 0 = N|1).
        #expect(both.insertionColumns(bond: 0) == 0..<2 && both.referenceColumns[0] == 2)
        let read = both.rows[1]
        #expect(text([read.bases[0], read.bases[1]]) == "CC" && read.position(at: 0) == 25)
        #expect(read.position(at: both.referenceColumns[0]) == 27 && read.position(at: both.referenceColumns[dna.count - 1]) == 24)
        #expect(read.bases[both.referenceColumns[50]] == MultipleAlignment.outside && read.bases[both.referenceColumns[24]] != MultipleAlignment.outside)
        #expect(read.differences.count == 1 && read.differences[0].referenceBoundary == 0)
        // The whole circular read covers every bond, so it is gapped (not outside) at the origin insertion.
        let lap = both.rows[2]
        #expect(lap.orientation == .reverse && lap.bases[0] == MultipleAlignment.gap && !lap.bases.contains(MultipleAlignment.outside))
        let changed = 40 // rotation 30 + oriented index 10
        #expect(lap.differences.map(\.referenceBoundary) == [changed] && both.columns[both.referenceColumns[changed]].substitutions == 1)
        #expect(both.columns[0].depth == 2 && both.columns[0].insertions == 1)
    }

    @Test func partialReadsKeepTerminalGapsOutside() throws {
        let queries = [ComparisonInput(id: "a", name: "A", bases: String(Array(dna)[10..<60])),
                       ComparisonInput(id: "b", name: "B", bases: insert("GG", at: 10, into: String(Array(dna)[40..<90]))),
                       ComparisonInput(id: "c", name: "C", bases: String(Array(dna)[70..<98]))]
        let msa = try MultipleAlignment.build(reference: reference(), queries: queries, intent: .partial)
        invariants(msa)
        let group = msa.insertionColumns(bond: 50)
        #expect(group.count == 2 && msa.rows[2].bases[group.lowerBound] == UInt8(ascii: "G"))
        #expect(msa.rows[1].bases[group.lowerBound] == MultipleAlignment.gap) // read A spans bond 50
        #expect(msa.rows[3].bases[group.lowerBound] == MultipleAlignment.outside) // read C does not
        #expect(msa.rows[1].bases[msa.referenceColumns[5]] == MultipleAlignment.outside && msa.rows[1].bases[msa.referenceColumns[60]] == MultipleAlignment.outside)
        #expect(msa.columns[msa.referenceColumns[5]].depth == 0 && msa.columns[msa.referenceColumns[5]].consensus == nil)
        #expect(msa.columns[msa.referenceColumns[45]].depth == 2 && msa.columns[msa.referenceColumns[45]].exact == 2)
        #expect(msa.rows.dropFirst().allSatisfy { $0.differences.allSatisfy { $0.kind == .insertion } })
    }

    @Test func mergingIsOrderIndependent() throws {
        var substituted = Array(dna); substituted[20] = "G"
        let inputs = [ComparisonInput(id: "1", name: "1", bases: insert("GG", at: 40)), ComparisonInput(id: "2", name: "2", bases: insert("TTTT", at: 40)),
                      ComparisonInput(id: "3", name: "3", bases: String(substituted)), ComparisonInput(id: "4", name: "4", bases: String(Array(dna)[30..<80]))]
        let comparisons = try inputs.map { try ComparisonEngine.compare(reference: reference(), query: $0, intent: .partial) }
        let forward = try MultipleAlignment(merging: comparisons)
        let shuffled = try MultipleAlignment(merging: [comparisons[3], comparisons[1], comparisons[0], comparisons[2]])
        invariants(forward); invariants(shuffled)
        #expect(forward.columns == shuffled.columns && forward.referenceColumns == shuffled.referenceColumns)
        for row in forward.rows {
            let other = try #require(shuffled.rows.first { $0.id == row.id })
            #expect(other.bases == row.bases && other.positions == row.positions && other.differences == row.differences)
        }
    }

    @Test func limitsAndSharedReference() throws {
        let many = (0..<33).map { ComparisonInput(name: "\($0)", bases: dna) }
        #expect(throws: (any Error).self) { try MultipleAlignment.build(reference: reference(), queries: many, intent: .whole) }
        #expect(throws: (any Error).self) { try MultipleAlignment.build(reference: reference(), queries: [], intent: .whole) }
        let one = try ComparisonEngine.compare(reference: reference(), query: ComparisonInput(name: "q", bases: dna), intent: .whole)
        let other = try ComparisonEngine.compare(reference: reference(dna + "A"), query: ComparisonInput(name: "q", bases: dna), intent: .whole)
        #expect(throws: (any Error).self) { try MultipleAlignment(merging: [one, other]) }
        // Unplaced reads stay entirely outside, with no inferred agreement.
        let unplaced = try MultipleAlignment.build(reference: reference(), queries: [ComparisonInput(name: "A", bases: String(repeating: "A", count: 80))], intent: .partial)
        #expect(!unplaced.rows[1].placed && unplaced.rows[1].bases.allSatisfy { $0 == MultipleAlignment.outside })
        #expect(unplaced.columns.allSatisfy { $0.depth == 0 })
    }

    @Test func thirtyTwoTenKilobaseReadsAndCancellation() async throws {
        var state: UInt64 = 0x3253A
        func next(_ bound: Int) -> Int { state = state &* 6364136223846793005 &+ 1; return Int((state >> 33) % UInt64(bound)) }
        let alphabet = Array("ACGT".utf8)
        let bases = (0..<10_000).map { _ in alphabet[next(4)] }
        let reference = ComparisonInput(id: "10kb", name: "10 kb", bases: String(decoding: bases, as: UTF8.self))
        let queries = (0..<32).map { index -> ComparisonInput in
            var read = bases
            for _ in 0..<6 {
                let at = 50 + next(9_800)
                switch next(3) {
                case 0: read[at] = read[at] == 65 ? 67 : 65
                case 1: read.insert(contentsOf: (0..<(1 + next(4))).map { _ in alphabet[next(4)] }, at: at)
                default: read.removeSubrange(at..<(at + 1 + next(3)))
                }
            }
            return ComparisonInput(id: "\(index)", name: "read \(index)", bases: String(decoding: read, as: UTF8.self))
        }
        let began = Date()
        let comparisons = try queries.map { try ComparisonEngine.compare(reference: reference, query: $0, intent: .whole) }
        let aligned = Date()
        let msa = try MultipleAlignment(merging: comparisons)
        let merged = Date().timeIntervalSince(aligned)
        print("Multiple alignment, 32 × 10 kb: pairwise \(Int(aligned.timeIntervalSince(began) * 1000)) ms, merge \(Int(merged * 1000)) ms")
        invariants(msa)
        #expect(merged < 2)
        let task = Task.detached { try MultipleAlignment.build(reference: reference, queries: queries, intent: .whole) }
        task.cancel()
        do { _ = try await task.value; Issue.record("Cancellation ignored") } catch is CancellationError {} catch { throw error }
    }
}
