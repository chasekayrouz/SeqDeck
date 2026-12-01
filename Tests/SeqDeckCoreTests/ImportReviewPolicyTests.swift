import Foundation
import Testing
@testable import SeqDeckCore

/// Thread-safe progress log for the preview's @Sendable callback.
private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries = [[Int]]()
    func append(_ done: Int, _ total: Int) { lock.lock(); entries.append([done, total]); lock.unlock() }
    var values: [[Int]] { lock.lock(); defer { lock.unlock() }; return entries }
}

extension SnapGeneImportTests {
    @Test func testOnlyASingleCleanFileSkipsReview() async throws {
        let repo = try repository()
        let clean = try file("clean.fasta", ">a\nACGTAC\n>b\nGGGTTT\n")
        #expect(try await !repo.previewImport(urls: [clean]).needsReview)
        // SnapGene notes (methylation, primers) are warnings, so they are always shown first.
        #expect(try await repo.previewImport(urls: [try file("circular.dna", SnapGeneFixture.circular)]).needsReview)
        #expect(try await !repo.previewImport(urls: [try file("linear.dna", SnapGeneFixture.linear)]).needsReview)
        #expect(try await repo.previewImport(urls: [clean, try file("other.fasta", ">c\nCCCCAA\n")]).needsReview)
        #expect(try await repo.previewImport(urls: [try file("bad.gb", "LOCUS broken\n")]).needsReview)
        #expect(try await repo.previewImport(urls: [try file("twice.fasta", ">a\nACGTAC\n>a2\nacgtac\n")]).needsReview)
        _ = try await repo.importSequences(urls: [clean], folderID: nil)
        #expect(try await repo.previewImport(urls: [clean]).needsReview)
        #expect(try await repo.previewImport(urls: [clean]).failedFiles.isEmpty)
    }

    @Test func testSkipDuplicatesUnchecksOnlyExactCopies() async throws {
        let repo = try repository()
        let live = try await repo.importSequences(urls: [try file("stored.dna", SnapGeneFixture.linear)], folderID: nil)[0]
        let gone = try await repo.importSequences(urls: [try file("gone.fasta", ">gone\nTTTTGGGGCC\n")], folderID: nil)[0]
        try await repo.setTrashed(ids: [gone], trashed: true)
        let linearDNA = try await repo.record(id: live).bases
        let preview = try await repo.previewImport(urls: [
            try file("again.dna", SnapGeneFixture.linear),                    // exact live duplicate
            try file("loose.fasta", ">loose\n\(linearDNA)\n"),               // same DNA, unknown topology
            try file("trash.fasta", ">t\nTTTTGGGGCC\n>n1\nAACCAACC\n>n2\naaccaacc\n>n3\nAACCAACC\n"),
            try file("missing.fasta", Data([0xFF, 0x00]))])
        let id = { (file: Int, sequence: Int) in ImportItemID(file: file, sequence: sequence) }
        #expect(preview.failedFiles.map(\.filename) == ["missing.fasta"])
        // Library, Trash and later in-batch exact copies; the first in-batch copy and topology mismatches stay.
        #expect(preview.exactDuplicates == [id(0, 0), id(2, 0), id(2, 2), id(2, 3)])
        #expect(preview.items[1].duplicates.map(\.match) == [.sameDNA])

        let included = Set(preview.items.map(\.id)).subtracting(preview.exactDuplicates)
        let skipping = preview.skipping(including: included)
        #expect(skipping == preview.exactDuplicates)
        let before = try await repo.records().count
        let ids = try await repo.importSequences(preview, folderID: nil, skipping: skipping)
        #expect(try await ids.asyncMap { try await repo.record(id: $0).summary.name } == ["loose", "n1"])
        #expect(try await repo.records().count == before + 2)
    }

    @Test func testPreviewReportsProgressAndStopsWhenCancelled() async throws {
        let repo = try repository()
        let urls = [try file("a.fasta", ">a\nACGT\n"), try file("bad.dna", Data([0, 1, 2])), try file("c.fasta", ">c\nGGCC\n")]
        let log = ProgressLog()
        let preview = try await repo.previewImport(urls: urls) { log.append($0, $1) }
        #expect(log.values == [[1, 3], [2, 3], [3, 3]] && preview.files.count == 3)

        // Cancelling between files throws and reports nothing further; nothing is ever written.
        let partial = ProgressLog()
        let stopped = Task { () throws -> ImportPreview in
            try await repo.previewImport(urls: urls) { done, total in
                partial.append(done, total)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { try await stopped.value }
        #expect(partial.values == [[1, 3]])
        let early = Task { () throws -> ImportPreview in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await repo.previewImport(urls: urls)
        }
        await #expect(throws: CancellationError.self) { try await early.value }
        #expect(try await repo.rowCounts().allSatisfy { $0 == 0 })
    }
}

private extension Array {
    func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var result = [T]()
        for element in self { result.append(try await transform(element)) }
        return result
    }
}
