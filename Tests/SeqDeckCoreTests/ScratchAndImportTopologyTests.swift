import Foundation
import Testing
@testable import SeqDeckCore

extension RepositoryTests {
    // MARK: Scratch tabs

    @Test func unsavedScratchRecordMatchesWhatSavingStores() async throws {
        let raw = "acgt nnry\n12 GGCC\n"
        let pasted = try PastedText.parse(raw)
        #expect(pasted.takesDeclaredTopology)
        let record = try pasted.unsavedRecord(id: "scratch-1", name: "  Primer region  ", declaredTopology: .circular)
        #expect(record.id == "scratch-1" && record.summary.name == "Primer region" && record.summary.folderID == nil)
        #expect(record.bases == "ACGTNNRYGGCC" && record.summary.length == 12 && record.topology == .circular && record.summary.topology == .circular)
        #expect(record.versionID.isEmpty && record.notes == nil && record.features.isEmpty && !record.summary.isScratch)
        #expect(try pasted.unsavedRecord(id: "x", name: nil, declaredTopology: .unknown).summary.name == PastedText.defaultName)
        // Saving the same text stores the same DNA, topology and checksum, and the exact bytes.
        let repo = try Repository(url: databaseURL)
        let id = try await repo.createRecords(pastedText: raw, name: "Primer region", declaredTopology: .circular, folderID: nil, scratch: true)[0]
        let saved = try await repo.record(id: id)
        #expect(saved.bases == record.bases && saved.topology == record.topology && saved.sha256 == record.sha256 && saved.summary.isScratch)
        #expect(try await repo.originalSource(recordID: id).bytes == Data(raw.utf8))
        // GenBank keeps its LOCUS topology and features; FASTA takes its header as the name.
        let gb = try String(contentsOf: genbank(), encoding: .utf8)
        let genBank = try PastedText.parse(gb)
        #expect(!genBank.takesDeclaredTopology)
        let shown = try genBank.unsavedRecord(id: "scratch-2", name: nil, declaredTopology: .unknown)
        #expect(shown.topology == .circular && shown.features.count > 5 && shown.metadata != nil)
        #expect(throws: (any Error).self) { try genBank.unsavedRecord(id: "x", name: nil, declaredTopology: .linear) }
        #expect(try PastedText.parse(">Named insert\nACGT\n").unsavedRecord(id: "x", name: nil, declaredTopology: .linear).summary.name == "Named insert")
        // One sequence per tab; names follow record rules.
        #expect(throws: (any Error).self) { try PastedText.parse(">a\nAC\n>b\nGT\n").unsavedRecord(id: "x", name: nil, declaredTopology: .unknown) }
        #expect(throws: (any Error).self) { try pasted.unsavedRecord(id: "x", name: " \n ", declaredTopology: .unknown) }
        // Nothing reached the repository except the explicit save.
        #expect(try await repo.records(matching: LibraryQuery(scratchpad: .included)).map(\.id) == [id])
    }

    // MARK: Topology per imported FASTA sequence

    @Test func importReviewDeclaresTopologyPerFASTASequenceAtomically() async throws {
        let repo = try Repository(url: databaseURL)
        let fasta = try file("three.fasta", ">one\nACGTACGT\n>two\nGGCCGGCC\n>three\nTTAATTAA\n")
        let preview = try await repo.previewImport(urls: [fasta, genbank()])
        let one = ImportItemID(file: 0, sequence: 0), two = ImportItemID(file: 0, sequence: 1), three = ImportItemID(file: 0, sequence: 2)
        let gbItem = ImportItemID(file: 1, sequence: 0)
        // Only FASTA items take a declaration; a refused batch stores nothing.
        await #expect(throws: (any Error).self) {
            try await repo.importSequences(preview, folderID: nil, declaredTopologies: [one: .circular, gbItem: .linear])
        }
        await #expect(throws: (any Error).self) {
            try await repo.importSequences(preview, folderID: nil, declaredTopologies: [ImportItemID(file: 0, sequence: 9): .linear])
        }
        #expect(try await repo.records(matching: LibraryQuery(scratchpad: .included)).isEmpty)
        // Per-item choices override the batch value; `.unknown` declares none.
        let ids = try await repo.importSequences(preview, folderID: nil, skipping: [three], declaredTopology: .linear,
                                                 declaredTopologies: [one: .circular, two: .unknown], scratch: true)
        #expect(ids.count == 3)
        let first = try await repo.record(id: ids[0]), second = try await repo.record(id: ids[1]), plasmid = try await repo.record(id: ids[2])
        #expect(first.topology == .circular && second.topology == .unknown && plasmid.topology == .circular)
        #expect(first.summary.isScratch && plasmid.summary.isScratch)
        #expect(try await repo.versionOperation(versionID: first.versionID) == .imported(ImportOrigin(source: .file, declaredTopology: .circular)))
        #expect(try await repo.versionOperation(versionID: second.versionID) == nil)
        // Without per-item choices the batch value applies (FASTA only, as before).
        let batch = try await repo.importSequences(preview, folderID: nil, skipping: [one, two, gbItem], declaredTopology: .linear)
        #expect(try await repo.record(id: batch[0]).topology == .linear)
        try validateLibrary()
        #expect(try await repo.integrityCheck() == "ok")
    }

    // MARK: Workspace

    @Test func workspaceKeepsTheScratchpadLocation() async throws {
        let repo = try Repository(url: databaseURL)
        #expect(try await repo.recoverWorkspace(WorkspaceState(location: "scratchpad")).state.location == "scratchpad")
        #expect(try await repo.recoverWorkspace(WorkspaceState(location: "nowhere")).state.location == "all")
    }
}
