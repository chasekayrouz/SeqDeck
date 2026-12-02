import Foundation
import Testing
@testable import SeqDeckCore

extension RepositoryTests {
    @Test func renameAndMovesPersistWithoutChangingIdentityProvenanceOrTimestamps() async throws {
        let repo = try Repository(url: databaseURL)
        let a = try await repo.createFolder(name: "A", parentID: nil)
        let nested = try await repo.createFolder(name: "Nested", parentID: a)
        let b = try await repo.createFolder(name: "B", parentID: nil)
        let ids = try await repo.importFASTA(urls: [file(">original header\nACGT\n>second\nTTTT\n")], folderID: a)
        let before = try await repo.record(id: ids[0])
        let raw = try SQLite(path: databaseURL.path)
        let beforeFolder = try raw.query("SELECT created_at FROM folders WHERE id = ?", [.text(a)])[0].string("created_at")
        try await repo.renameRecord(id: ids[0], name: "Renamed")
        try await repo.renameFolder(id: a, name: "Renamed Folder")
        try await repo.moveRecords(ids: ids, toFolderID: nested)
        try await repo.moveFolder(id: nested, toParentID: b)
        raw.close()
        await repo.closeForRelaunch()
        let reopened = try Repository(url: databaseURL)
        let reader = try SQLite(path: databaseURL.path, mode: .readOnly)
        let after = try await reopened.record(id: ids[0])
        #expect(after.id == before.id && after.bases == before.bases && after.sha256 == before.sha256)
        #expect(after.originalHeader == before.originalHeader && after.summary.sourceName == before.summary.sourceName)
        #expect(after.summary.importedAt == before.summary.importedAt && after.summary.deletedAt == before.summary.deletedAt)
        #expect(after.summary.name == "Renamed" && after.summary.folderID == nested && after.summary.folderPath == "B / Nested")
        #expect(try reader.query("SELECT created_at FROM folders WHERE id = ?", [.text(a)])[0].string("created_at") == beforeFolder)
        try await reopened.moveRecords(ids: ids, toFolderID: nil)
        #expect(try await reopened.records(rootOnly: true).count == 2)
        try await reopened.moveFolder(id: nested, toParentID: nil)
        #expect(try await reopened.folders().first(where: { $0.id == nested })?.parentID == nil)
        #expect(try await reopened.integrityCheck() == "ok")
    }

    @Test func bulkMoveRollsBackOnMissingRecordOrDestination() async throws {
        let repo = try Repository(url: databaseURL)
        let folder = try await repo.createFolder(name: "A", parentID: nil)
        let ids = try await repo.importFASTA(urls: [file(">one\nACGT\n>two\nTTTT\n")], folderID: folder)
        await #expect(throws: (any Error).self) { try await repo.moveRecords(ids: ids + ["missing"], toFolderID: nil) }
        #expect(try await repo.records(folderID: folder).count == 2)
        await #expect(throws: (any Error).self) { try await repo.moveRecords(ids: ids, toFolderID: "missing") }
        #expect(try await repo.records(folderID: folder).count == 2)
        for invalid in ["", "  \n", "name\0suffix", "two\nlines"] {
            await #expect(throws: (any Error).self) { try await repo.renameRecord(id: ids[0], name: invalid) }
            await #expect(throws: (any Error).self) { try await repo.renameFolder(id: folder, name: invalid) }
        }
        await #expect(throws: (any Error).self) { try await repo.renameRecord(id: "missing", name: "name") }
        await #expect(throws: (any Error).self) { try await repo.renameFolder(id: "missing", name: "name") }
        #expect(try await repo.record(id: ids[0]).summary.name == "one")
    }

    @Test func folderCyclesAndNonemptyDeletionArePreventedIncludingTrash() async throws {
        let repo = try Repository(url: databaseURL)
        let a = try await repo.createFolder(name: "A", parentID: nil)
        let b = try await repo.createFolder(name: "B", parentID: a)
        let c = try await repo.createFolder(name: "C", parentID: b)
        for destination in [a, b, c, "missing"] {
            await #expect(throws: (any Error).self) { try await repo.moveFolder(id: a, toParentID: destination) }
        }
        await #expect(throws: (any Error).self) { try await repo.moveFolder(id: "missing", toParentID: nil) }
        await #expect(throws: (any Error).self) { try await repo.deleteEmptyFolder(id: a) }
        let ids = try await repo.importFASTA(urls: [file(">keep\nACGT\n")], folderID: c)
        try await repo.setTrashed(ids: ids, trashed: true)
        await #expect(throws: (any Error).self) { try await repo.deleteEmptyFolder(id: c) }
        try await repo.moveRecords(ids: ids, toFolderID: nil)
        try await repo.deleteEmptyFolder(id: c)
        try await repo.deleteEmptyFolder(id: b)
        try await repo.deleteEmptyFolder(id: a)
        #expect(try await repo.folders().isEmpty)
        #expect(try await repo.records(trash: true).count == 1)
        #expect(try await repo.integrityCheck() == "ok")
    }

    @Test func duplicateSiblingNamesAreDeliberatelySupported() async throws {
        let repo = try Repository(url: databaseURL)
        let first = try await repo.createFolder(name: "same", parentID: nil)
        let second = try await repo.createFolder(name: "same", parentID: nil)
        let third = try await repo.createFolder(name: "different", parentID: first)
        try await repo.renameFolder(id: third, name: "same")
        try await repo.moveFolder(id: third, toParentID: nil)
        #expect(Set([first, second, third]).count == 3)
        #expect(try await repo.folders().filter { $0.name == "same" && $0.parentID == nil }.count == 3)
        let backup = try await repo.backup()
        _ = try await repo.restore(from: backup)
        #expect(try await repo.folders().count == 3)
    }

    @Test func workspaceRecoveryDropsStaleIDsButChecksValidPayloads() async throws {
        let repo = try Repository(url: databaseURL)
        let folder = try await repo.createFolder(name: "A", parentID: nil)
        let ids = try await repo.importFASTA(urls: [file(">one\nACGT\n>two\nTTTT\n")], folderID: nil)
        let saved = WorkspaceState(location: folder, tabIDs: [ids[1], "missing", ids[0], ids[1]], activeID: "missing", inspectorVisible: false)
        let stateURL = directory.appendingPathComponent("workspace.json")
        try saved.save(to: stateURL)
        #expect(WorkspaceState.load(from: stateURL) == saved)
        let encoded = try String(contentsOf: stateURL, encoding: .utf8)
        #expect(!encoded.contains("ACGT") && !encoded.contains("TTTT"))
        try await repo.deleteEmptyFolder(id: folder)
        let recovered = try await repo.recoverWorkspace(WorkspaceState.load(from: stateURL))
        #expect(recovered.state.location == "all")
        #expect(recovered.state.tabIDs == [ids[1], ids[0]])
        #expect(recovered.state.activeID == ids[0] && !recovered.state.inspectorVisible)
        try Data("invalid JSON".utf8).write(to: stateURL)
        #expect(WorkspaceState.load(from: stateURL) == WorkspaceState())
        let raw = try SQLite(path: databaseURL.path)
        try raw.execute("UPDATE records SET bases = 'AAAA' WHERE id = ?", [.text(ids[0])])
        await #expect(throws: (any Error).self) { try await repo.recoverWorkspace(saved) }
    }

    @Test func globalSearchIncludesRenamedRecordsOriginalHeadersSourcesAndAncestorPaths() async throws {
        let repo = try Repository(url: databaseURL)
        let a = try await repo.createFolder(name: "Freezer Alpha", parentID: nil)
        let b = try await repo.createFolder(name: "Shelf Beta", parentID: a)
        let c = try await repo.createFolder(name: "Other", parentID: nil)
        let ids = try await repo.importFASTA(urls: [file("source-name.fasta", ">original header\nACGT\n")], folderID: b)
        let other = try await repo.importFASTA(urls: [file("other.fasta", ">same\nTTTT\n")], folderID: c)
        try await repo.renameRecord(id: ids[0], name: "same")
        for query in ["same", "original", "source-name", "freezer alpha", "Alpha / Shelf"] {
            #expect(try await repo.records(search: query).contains { $0.id == ids[0] })
        }
        #expect(try await repo.records(search: "same").count == 2)
        #expect(try await repo.records(folderID: c, search: "same").map(\.id) == other)
        #expect(try await repo.records(search: "original").first?.folderPath == "Freezer Alpha / Shelf Beta")
        try await repo.renameFolder(id: a, name: "Renamed ancestor")
        #expect(try await repo.records(search: "freezer alpha").isEmpty)
        #expect(try await repo.records(search: "renamed ancestor").count == 1)
        try await repo.setTrashed(ids: ids, trashed: true)
        #expect(try await repo.records(search: "original").isEmpty)
        #expect(try await repo.records(trash: true, search: "original").count == 1)
    }
}
