import Foundation
import Testing
@testable import SeqDeckCore

struct AffineComparisonTests {
    private var fixtures: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures")
    }
    @Test(arguments: [ComparisonIntent.whole, .partial])
    func syntheticCircularDeletion(intent: ComparisonIntent) throws {
        let referenceURL = fixtures.appendingPathComponent("RegressionGenBank/synthetic-circle.gb")
        let queryURL = fixtures.appendingPathComponent("RegressionGenBank/synthetic-deletion.gbk")
        let source = try Data(contentsOf: queryURL)
        let reference = try ComparisonInput.load(urls: [referenceURL])[0]
        let query = try ComparisonInput.load(urls: [queryURL])[0]
        #expect(query.sourceSHA256 == "184fae866bfb3488d98c0ed8b86c87782afa2c4e0a4fa440239847aed5d4a1e2")
        #expect(reference.bases.count == 10883 && query.bases.count == 10837)
        let result = try ComparisonEngine.compare(reference: reference, query: query, intent: intent)
        ComparisonTests().accounting(result)
        #expect(result.orientation == .reverse)
        #expect(result.editDistance == 48 && result.alignmentCost == 59)
        #expect(result.coveredBases == 10883 && result.differences.count == 3)
        let deletion = try #require(result.differences.first { $0.kind == .deletion })
        #expect(deletion.affectedBases == 46)
        #expect(result.columns[deletion.columns].compactMap(\.referencePosition) == Array(4404..<4450))
        let substitutions = result.columns.filter { $0.kind == .substitution }
        #expect(substitutions.compactMap(\.referencePosition) == [2500, 4248])
        #expect(substitutions.allSatisfy { $0.referenceBase == 67 && $0.queryBase == 84 })
        #expect(try Data(contentsOf: queryURL) == source)
        // Repeat exactly: tied path handling must not depend on UUIDs/dictionary order.
        let repeated = try ComparisonEngine.compare(reference: reference, query: query, intent: intent)
        #expect(result.columns == repeated.columns)
    }

    private var reference: String {
        var state: UInt64 = 0xA7719
        let alphabet = Array("ACGT".utf8)
        return String(decoding: (0..<280).map { _ in
            state = state &* 6364136223846793005 &+ 1
            return alphabet[Int((state >> 32) % 4)]
        }, as: UTF8.self)
    }
    @Test(arguments: ["identical", "single", "several", "insertion", "deletion", "long", "separate", "nearby", "mixed", "terminal"])
    func ordinaryDifferencesRemainDistinct(kind: String) throws {
        let r = reference
        var q = Array(r), expected: [(DifferenceKind, Int)] = [], cost = 0
        func mutate(_ p: Int) { q[p] = q[p] == "A" ? "C" : "A" }
        switch kind {
        case "single": mutate(32); expected = [(.substitution,1)]; cost = 4
        case "several":
            for p in [32,121,246] { mutate(p) }; expected = Array(repeating:(.substitution,1),count:3); cost = 12
        case "insertion": q.insert(contentsOf:Array("AGT"),at:95); expected = [(.insertion,3)]; cost = 8
        case "deletion": q.removeSubrange(95..<98); expected = [(.deletion,3)]; cost = 8
        case "long": q.removeSubrange(95..<141); expected = [(.deletion,46)]; cost = 51
        case "separate":
            q.removeSubrange(190..<199); q.removeSubrange(55..<61)
            expected = [(.deletion,6),(.deletion,9)]; cost = 25
        case "nearby":
            q.removeSubrange(113..<122); q.removeSubrange(95..<101)
            expected = [(.deletion,6),(.deletion,9)]; cost = 25
        case "mixed": mutate(190); q.insert(contentsOf:Array("AGT"),at:70); expected = [(.insertion,3),(.substitution,1)]; cost = 12
        case "terminal": q.insert(contentsOf:Array("GGT"),at:0); q.append(contentsOf:Array("CCA")); expected = [(.insertion,3),(.insertion,3)]; cost = 16
        default: break
        }
        for reverse in [false,true] {
            let input = reverse ? ComparisonEngine.reverseComplement(String(q)) : String(q)
            let result = try ComparisonTests().run(input,reference:r)
            ComparisonTests().accounting(result)
            #expect(result.alignmentCost == cost)
            #expect(result.differences.map(\.kind) == expected.map(\.0))
            #expect(result.differences.map(\.affectedBases) == expected.map(\.1))
            if kind == "separate" {
                let a = result.differences[0].columns.upperBound, b = result.differences[1].columns.lowerBound
                #expect(b-a >= 120 && result.columns[a..<b].allSatisfy { $0.kind == nil })
            }
        }
    }

    @Test func partialReferenceFlanksAreFreeButQueryOverhangsAreNotClipped() throws {
        let r = reference
        let core = String(r.dropFirst(80).prefix(100))
        let exact = try ComparisonTests().run(core,reference:r,intent:.partial)
        #expect(exact.alignmentCost == 0 && exact.coveredBases == 100 && exact.differences.isEmpty)
        #expect(exact.columns.first?.referencePosition == 80)
        // Unmatched query ends still participate; this workflow is not quality trimming.
        let overhang = "NNNN" + core + "NNN"
        let result = try ComparisonTests().run(overhang,reference:r,intent:.partial)
        ComparisonTests().accounting(result)
        #expect(result.unalignedQueryBases == 0 && !result.differences.isEmpty)
        #expect(result.columns.filter { $0.queryBase == 78 }.count == 7)
        #expect(result.coveredBases < r.count)
    }

    @Test func nativeAffineCostsMatchIndependentOracle() throws {
        struct Oracle: Decodable {
            struct Case: Decodable { let reference: String; let query: String; let cost: Int }
            let affineRefinements: [Case]
        }
        let oracle = try JSONDecoder().decode(Oracle.self, from: Data(contentsOf: fixtures.appendingPathComponent("Comparison/oracle.json")))
        for c in oracle.affineRefinements {
            let result = try AffineAlignment.align(query:Array(c.query.utf8),reference:Array(c.reference.utf8),
                                                  unitDistance:max(c.reference.count,c.query.count),traceback:true)
            #expect(result.cost == c.cost, "\(c.reference) / \(c.query)")
        }
    }

    @Test func workLimitAndCancellationFailExplicitly() async throws {
        #expect(throws: (any Error).self) {
            try AffineAlignment.align(query:Array(String(repeating:"A",count:20_000).utf8),
                                      reference:Array(String(repeating:"C",count:20_000).utf8),unitDistance:20_000,traceback:true)
        }
        let task = Task {
            try Task.checkCancellation()
            return try AffineAlignment.align(query:Array(reference.utf8),reference:Array(reference.utf8),unitDistance:0,traceback:true)
        }
        task.cancel()
        do { _ = try await task.value; Issue.record("Cancellation ignored") } catch is CancellationError {} catch { throw error }
    }
}
