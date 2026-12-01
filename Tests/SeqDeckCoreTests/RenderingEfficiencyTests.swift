import Foundation
import Testing
@testable import SeqDeckCore

struct RenderingEfficiencyTests {
    private func content(_ features: [SequenceFeature]) -> RecordVersionContent {
        RecordVersionContent(name: "synthetic", originalHeader: "", bases: "ATGGCNTAA", topology: .linear, metadata: nil, features: features, notes: nil)
    }
    private func feature(_ qualifiers: [FeatureQualifier] = []) throws -> SequenceFeature {
        try AnnotationForms.newFeature(type: "CDS", label: "synthetic", location: "1..9", qualifiers: qualifiers, length: 9)
    }

    @Test func cancellableAnalysisMatchesSynchronousResults() throws {
        let feature = try feature()
        let dna = Array("ATGGCNTAA".utf8)
        let expected = try #require(Translation.evaluate(feature, dna: dna))
        let actual = try #require(try Translation.evaluateCancellable(feature, dna: dna))
        #expect(actual.codons == expected.codons)
        #expect(actual.derived == expected.derived)
        #expect(actual.message == expected.message)
        #expect(try SelectionAnalysis.proteinCancellable(feature, dna: dna) == SelectionAnalysis.protein(feature, dna: dna))
        let old = content([feature])
        #expect(try VersionDiff.compareCancellable(old, old) == VersionDiff.compare(old, old))
    }

    @Test func diffKeepsRepeatedQualifierOrderAndRawChanges() throws {
        let old = try feature([AnnotationForms.makeQualifier("note", "first"), AnnotationForms.makeQualifier("note", "second")])
        let reordered = old.replacing(qualifiers: old.qualifiers.reversed())
        let a = content([old]), b = content([reordered])
        let diff = VersionDiff.compare(a, b)
        #expect(diff.features.count == 1)
        #expect(diff.features.first?.details == ["/note first; second → second; first"])
        #expect(try VersionDiff.compareCancellable(a, b) == diff)
        let rawOnly = old.replacing(qualifiers: [FeatureQualifier(key: "note", value: "first", raw: "/note=first"), old.qualifiers[1]])
        #expect(VersionDiff.compare(a, content([rawOnly])).features.count == 1)
    }

    @Test func cancelledAnalysisStopsBeforeWork() async throws {
        let feature = try feature(), snapshot = content([])
        let stopped = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            var count = 0
            do { _ = try Translation.evaluateCancellable(feature, dna: Array("ATGGCNTAA".utf8)) } catch is CancellationError { count += 1 } catch {}
            do { _ = try SelectionAnalysis.proteinCancellable(feature, dna: Array("ATGGCNTAA".utf8)) } catch is CancellationError { count += 1 } catch {}
            do { _ = try VersionDiff.compareCancellable(snapshot, snapshot) } catch is CancellationError { count += 1 } catch {}
            // No stop codon: this used to scan an entire circle before checking cancellation.
            do { _ = try ORFFinder.find(Array(repeating: 65, count: 100_000), circular: true) } catch is CancellationError { count += 1 } catch {}
            return count
        }.value
        #expect(stopped == 4)
    }

    @Test func cancelledSQLiteReadDoesNotPoisonConnection() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeck-cancel-\(UUID())")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let result = try await Task.detached {
            let db = try SQLite(path: temp.appendingPathComponent("scratch.sqlite").path)
            withUnsafeCurrentTask { $0?.cancel() }
            var stopped = false
            do { _ = try db.query("SELECT 1", cancellable: true) } catch is CancellationError { stopped = true }
            // Ordinary writes/reads retain their original completion semantics.
            try db.execute("CREATE TABLE scratch(value INTEGER)")
            try db.execute("INSERT INTO scratch VALUES (7)")
            let value = try db.query("SELECT value FROM scratch").first?.int("value")
            return stopped && value == 7
        }.value
        #expect(result)
    }

    @Test func residueNamesPreserveAllSymbols() {
        let expected = ["Ala", "Cys", "Asp", "Glu", "Phe", "Gly", "His", "Ile", "Lys", "Leu", "Met", "Asn", "Pro", "Gln", "Arg", "Ser", "Thr", "Val", "Trp", "Tyr", "Ter", "Xaa"]
        #expect(Array("ACDEFGHIKLMNPQRSTVWY*X").map(Translation.threeLetter) == expected)
    }

    @Test func runningSQLiteReadRespondsToCancellation() async throws {
        let ready = AsyncStream<Void>.makeStream()
        let worker = Task.detached {
            let db = try SQLite(path: ":memory:")
            ready.continuation.yield(())
            ready.continuation.finish()
            do {
                _ = try db.query("WITH RECURSIVE n(x) AS (VALUES(0) UNION ALL SELECT x+1 FROM n WHERE x<100000000) SELECT sum(x) FROM n", cancellable: true)
                return false
            } catch is CancellationError {
                return try db.query("SELECT 7 AS value").first?.int("value") == 7
            }
        }
        for await _ in ready.stream { break }
        try await Task.sleep(for: .milliseconds(10))
        worker.cancel()
        #expect(try await worker.value)
    }
}
