import Foundation
import Testing
@testable import SeqDeckCore

extension SnapGeneImportTests {
    @Test func largeDuplicateBatchKeepsCompleteMatchesAndImportsOneCopy() async throws {
        let repo = try repository(), count = 2_000
        let bytes = Data((0..<count).map { ">copy-\($0)\nACGTAC\n" }.joined().utf8)
        let source = try file("copies.fasta", bytes)
        let preview = try await repo.previewImport(urls: [source])
        let items = preview.items
        #expect(items.count == count && preview.needsReview)
        #expect(preview.exactDuplicates == Set(items.dropFirst().map(\.id)))
        for (index, item) in items.enumerated() {
            #expect(item.duplicates.isEmpty)
            #expect(item.batchDuplicates.count == count - 1)
            // Probe both sides of the omitted item, including the ends of the shared group.
            for position in Set([0, count - 2, max(0, index - 1), min(index, count - 2)]) {
                let expected = position < index ? position : position + 1
                #expect(item.batchDuplicates[position].item == items[expected].id)
                #expect(item.batchDuplicates[position].match == .sameDNAAndTopology)
            }
        }
        let ids = try await repo.importSequences(preview, folderID: nil, skipping: preview.exactDuplicates)
        #expect(ids.count == 1)
        let id = try #require(ids.first)
        #expect(try await repo.record(id: id).bases == "ACGTAC")
        #expect(try await repo.originalSource(recordID: id).bytes == bytes)
    }

    @Test func sharedLibraryGroupsPreserveTrashAndTopologyDifferences() async throws {
        let repo = try repository()
        let dna = "ACGTTGCA"
        let source = try file("linear.dna", SnapGeneFixture.file(flags: 0x02, dna: dna))
        let stored = try await repo.importSequences(urls: Array(repeating: source, count: 64), folderID: nil)
        try await repo.setTrashed(ids: [stored[0]], trashed: true)
        let preview = try await repo.previewImport(urls: [try file("unknown.fasta", ">first\n\(dna)\n>second\n\(dna)\n"), source])
        let items = preview.items
        #expect(preview.exactDuplicates == [items[1].id, items[2].id])
        for item in items {
            #expect(item.duplicates.count == stored.count)
            #expect(Set(item.duplicates.map(\.record.id)) == Set(stored))
            #expect(item.duplicates.last?.record.id == stored[0] && item.duplicates.last?.inTrash == true)
            #expect(item.duplicates.allSatisfy { $0.match == (item.topology == .linear ? .sameDNAAndTopology : .sameDNA) })
        }
        #expect(items[0].batchDuplicates.map(\.match) == [.sameDNAAndTopology, .sameDNA])
        #expect(items[2].batchDuplicates.map(\.match) == [.sameDNA, .sameDNA])
    }
}
