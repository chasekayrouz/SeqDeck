import Foundation
import Testing
@testable import SeqDeckCore

extension RepositoryTests {
    @Test func bundleSubtreeRoundTripsDuplicateSiblingsEmptyFoldersAndCheckedSubsets() async throws {
        let a = try await richLibrary("Source")
        let ancestor = try await a.repo.createFolder(name: "Outside the exported subtree", parentID: nil)
        let root = try await a.repo.createFolder(name: "Shared", parentID: ancestor)
        let left = try await a.repo.createFolder(name: "Same", parentID: root)
        let right = try await a.repo.createFolder(name: "Same", parentID: root)
        let leaf = try await a.repo.createFolder(name: "Nested", parentID: left)
        let empty = try await a.repo.createFolder(name: "Empty", parentID: root)
        let trashOnly = try await a.repo.createFolder(name: "Trash only", parentID: empty)
        try await a.repo.moveRecords(ids: [a.plasmid], toFolderID: leaf)
        try await a.repo.moveRecords(ids: [a.source], toFolderID: right)
        try await a.repo.moveRecords(ids: [a.trashed], toFolderID: trashOnly)
        let reviewed = try await a.repo.previewBundleSubtree(folderID: root)
        #expect(reviewed.root.parentID == nil)
        #expect(Set(reviewed.folders.map(\.id)) == [root, left, right, leaf, empty, trashOnly])
        #expect(Set(reviewed.records.map(\.id)) == [a.plasmid, a.source])

        let url = try bundleURL("subtree")
        let originalIDs = try identities(a.url)
        let sourcePlacements = try await a.repo.recordPlacements(ids: [a.plasmid, a.source, a.trashed])
        let published = try await a.repo.exportBundle(subtree: reviewed, history: .full, to: url, protecting: a.url.deletingLastPathComponent())
        #expect(published.recordCount == 2 && published.folderCount == 6)
        #expect(try identities(a.url) == originalIDs)
        #expect(try await a.repo.recordPlacements(ids: [a.plasmid, a.source, a.trashed]) == sourcePlacements)
        let bURL = libraryURL("Destination")
        let b = try Repository(url: bURL)
        let destination = try await b.createFolder(name: "Incoming", parentID: nil)
        let existing = try await b.createFolder(name: "Shared", parentID: destination)
        let preview = try await b.previewBundle(at: url)
        #expect(preview.subtreeName == "Shared" && preview.folderCount == 6)
        #expect(preview.records.map(\.sourceFolderID) == [leaf, right])
        #expect(preview.records.map(\.folderPath) == [["Shared", "Same", "Nested"], ["Shared", "Same"]])
        #expect(preview.records.allSatisfy { $0.folderDisplayPath.contains("Same [") })

        let partial = try await b.importBundle(preview, folderID: destination, skipping: [a.source], recreateFolderPaths: true)
        let partFolders = try await b.folders()
        #expect(partial.count == 1 && partFolders.count == 5)
        let copiedLeaf = try #require(partFolders.first { $0.name == "Nested" })
        #expect(try await b.record(id: partial[0]).summary.folderID == copiedLeaf.id)
        #expect(!partFolders.contains { $0.name == "Empty" || $0.name == "Trash only" })
        // The skipped record was a paste source in the checked record's history.
        try await expectCopy(of: a.plasmid, in: a.repo, as: partial[0], in: b, full: true, bundle: true)

        let first = try await b.importBundle(preview, folderID: destination, recreateFolderPaths: true)
        let again = try await b.importBundle(preview, folderID: destination, recreateFolderPaths: true)
        let allFolders = try await b.folders()
        let byID = Dictionary(uniqueKeysWithValues: allFolders.map { ($0.id, $0) })
        #expect(Set(first).isDisjoint(with: again))
        #expect(allFolders.filter { $0.name == "Shared" && $0.parentID == destination }.count == 4)
        #expect(!allFolders.contains { $0.parentID == existing })
        #expect(allFolders.filter { $0.name == "Empty" }.count == 2)
        #expect(allFolders.filter { $0.name == "Trash only" }.count == 2)
        var importedRoots = Set<String>()
        for ids in [first, again] {
            let placed = try await b.recordPlacements(ids: ids)
            let nested = try #require(placed.first { $0.id == ids[0] }?.folderID)
            let sibling = try #require(placed.first { $0.id == ids[1] }?.folderID)
            let nestedParent = try #require(byID[nested]?.parentID)
            #expect(nestedParent != sibling && byID[nestedParent]?.name == byID[sibling]?.name)
            let importedRoot = try #require(byID[sibling]?.parentID)
            #expect(byID[nestedParent]?.parentID == importedRoot && byID[importedRoot]?.parentID == destination)
            importedRoots.insert(importedRoot)
        }
        #expect(importedRoots.count == 2)
        #expect(try identities(bURL).isDisjoint(with: originalIDs))
        #expect(try RepositorySnapshots.fileSHA256(url) == published.sha256)
        try validate(bURL)
    }

    @Test func bundleFolderOnlyAndStaleReview() async throws {
        let aURL = libraryURL("A")
        let a = try Repository(url: aURL)
        let root = try await a.createFolder(name: "Parent", parentID: nil)
        let stale = try await a.previewBundleSubtree(folderID: root)
        _ = try await a.createFolder(name: "Child", parentID: root)
        let url = try bundleURL("empty-subtree")
        let protection = aURL.deletingLastPathComponent()
        await #expect(throws: (any Error).self) { try await a.exportBundle(subtree: stale, to: url, protecting: protection) }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        let review = try await a.previewBundleSubtree(folderID: root)
        let exported = try await a.exportBundle(subtree: review, to: url, protecting: protection)
        #expect(exported.recordCount == 0 && exported.folderCount == 2)

        let b = try Repository(url: libraryURL("B"))
        let preview = try await b.previewBundle(at: url)
        #expect(preview.records.isEmpty && preview.folderCount == 2 && preview.subtreeName == "Parent")
        #expect(try await b.importBundle(preview, folderID: nil).isEmpty)
        #expect(try await b.folders().isEmpty)
        #expect(try await b.importBundle(preview, folderID: nil, recreateFolderPaths: true).isEmpty)
        let folders = try await b.folders()
        let parent = try #require(folders.first { $0.name == "Parent" })
        #expect(parent.id != root && folders.contains { $0.name == "Child" && $0.parentID == parent.id })
    }

    @Test func bundleFolderGraphRejectsDamageAndRollsBackLateImportFailure() async throws {
        let aURL = libraryURL("A")
        let a = try Repository(url: aURL)
        let root = try await a.createFolder(name: "Parent", parentID: nil)
        let child = try await a.createFolder(name: "Child", parentID: root)
        let id = try await a.importFASTA(urls: [file(">Test\nACGT\n")], folderID: child)[0]
        let valid = try bundleURL("valid")
        try await a.exportBundle(recordIDs: [id], to: valid, protecting: aURL.deletingLastPathComponent())
        let bURL = libraryURL("B")
        let b = try Repository(url: bURL)
        let before = try tableCounts(bURL)
        let damages = [
            "UPDATE bundle_folders SET parent_id = '\(child)' WHERE id = '\(root)'",
            "UPDATE bundle_folders SET parent_id = '\(UUID().uuidString)' WHERE id = '\(child)'",
            "UPDATE bundle_records SET folder_id = '\(UUID().uuidString)'",
            "UPDATE bundle_records SET scratch = 1",
            "UPDATE bundle_info SET value = '\(child)' WHERE key = 'subtree_root_id'",
            "UPDATE bundle_folders SET name = 'Child' || char(0) || 'Trailing' WHERE id = '\(child)'",
            "UPDATE bundle_folders SET name = hex(zeroblob(2049)) WHERE id = '\(child)'",
            "INSERT INTO bundle_folders VALUES ('\(child.lowercased())', '\(root)', 'Duplicate UUID')",
            "ALTER TABLE bundle_folders ADD COLUMN unexpected TEXT",
            "INSERT INTO bundle_folders VALUES ('\(UUID().uuidString)', NULL, 'Orphan')"
        ]
        for (index, damage) in damages.enumerated() {
            let url = try bundleURL("bad-folder-\(index)")
            try FileManager.default.copyItem(at: valid, to: url)
            do {
                let db = try SQLite(path: url.path, mode: .snapshot)
                try db.execute("PRAGMA foreign_keys = OFF")
                try db.execute(damage)
            }
            let hash = try RepositorySnapshots.fileSHA256(url)
            await #expect(throws: (any Error).self) { try await b.previewBundle(at: url) }
            #expect(try RepositorySnapshots.fileSHA256(url) == hash)
        }

        let deep = try bundleURL("deep")
        try FileManager.default.copyItem(at: valid, to: deep)
        do {
            let db = try SQLite(path: deep.path, mode: .snapshot)
            var parent = child
            for _ in 1..<BundleFolderGraph.maximumDepth {
                let folder = UUID().uuidString
                try db.execute("INSERT INTO bundle_folders VALUES (?, ?, 'Nested')", [.text(folder), .text(parent)])
                parent = folder
            }
            try db.execute("UPDATE bundle_records SET folder_id = ?", [.text(parent)])
        }
        await #expect(throws: (any Error).self) { try await b.previewBundle(at: deep) }

        let preview = try await b.previewBundle(at: valid)
        #expect(try await b.importBundle(preview, folderID: nil, skipping: [id], recreateFolderPaths: true).isEmpty)
        #expect(try tableCounts(bURL) == before)
        try await b.executeForTesting("CREATE TEMP TRIGGER fail_bundle_version BEFORE INSERT ON record_versions BEGIN SELECT RAISE(ABORT, 'injected copy failure'); END")
        await #expect(throws: (any Error).self) { try await b.importBundle(preview, folderID: nil, recreateFolderPaths: true) }
        #expect(try tableCounts(bURL) == before)
        try await b.executeForTesting("DROP TRIGGER fail_bundle_version")
        let copied = try await b.importBundle(preview, folderID: nil, recreateFolderPaths: true)
        #expect(copied.count == 1)
        #expect(try await b.folders().count == 2)
        try validate(bURL)
    }

    @Test func bundleV1FolderLabelsRemainReadableButDoNotRecreatePaths() async throws {
        let aURL = libraryURL("A")
        let a = try Repository(url: aURL)
        let id = try await a.importFASTA(urls: [file(">Legacy\nACGT\n")], folderID: nil)[0]
        let current = try bundleURL("current")
        try await a.exportBundle(recordIDs: [id], to: current, protecting: aURL.deletingLastPathComponent())
        let older = try bundleURL("legacy")
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Fixtures/released-bundle-v1.sql").standardized
        do {
            let db = try SQLite(path: older.path, mode: .snapshot)
            let ddl = try String(contentsOf: fixture, encoding: .utf8)
            for statement in ddl.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ";") {
                try db.execute(String(statement))
            }
            try db.execute("ATTACH DATABASE ? AS current", [.text(current.path)])
            try db.execute("INSERT INTO bundle_info SELECT key, value FROM current.bundle_info WHERE key != 'subtree_root_id'")
            try db.execute("UPDATE bundle_info SET value = '1' WHERE key = 'format'")
            try db.execute("INSERT INTO imports SELECT * FROM current.imports")
            try db.execute("""
                INSERT INTO bundle_records SELECT id, import_id, created_at, '["Same","Same"]', scratch, head_version_id FROM current.bundle_records
                """)
            try db.execute("INSERT INTO record_versions SELECT * FROM current.record_versions")
        }
        let b = try Repository(url: libraryURL("B"))
        let destination = try await b.createFolder(name: "Incoming", parentID: nil)
        let preview = try await b.previewBundle(at: older)
        #expect(preview.records.first?.folderPath == ["Same", "Same"] && preview.folderCount == 0)
        #expect(preview.warnings.contains { $0.contains("folder labels only") })
        await #expect(throws: (any Error).self) { try await b.importBundle(preview, folderID: destination, recreateFolderPaths: true) }
        let ids = try await b.importBundle(preview, folderID: destination)
        #expect(ids.count == 1 && ids[0] != id)
        #expect(try await b.folders().map(\.id) == [destination])
        #expect(try await b.record(id: ids[0]).summary.folderID == destination)
        try SQLite(path: older.path, mode: .snapshot).execute("UPDATE bundle_records SET folder_path_json = '[\"\"]'")
        await #expect(throws: (any Error).self) { try await b.previewBundle(at: older) }
    }
}
