import Foundation
import Testing
@testable import SeqDeckApp
@testable import SeqDeckCore

/// `.seqdeck` bundles and selective restore through the model, in temporary libraries:
/// routing, previews, imports and restores as new records, and their library Undo entries.
extension Phase4IntegrationTests {
    func write(_ text: String, to url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// A library with "Reference" (from `populatedModel`) and "Second" in the folder "Shared".
    func bundleSource(in directory: URL) async throws -> (model: AppModel, reference: String, second: String) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let model = try await populatedModel(in: directory)
        let repository = try #require(model.repository)
        let reference = try #require(model.activeID)
        let folder = try await repository.createFolder(name: "Shared", parentID: nil)
        await model.importURLs([try write(">Second\nGGCCAATTGGCCAATTACGT\n", to: directory.appendingPathComponent("second.fasta"))], destination: folder)
        let second = try #require(try await repository.records().first { $0.name == "Second" }?.id)
        await model.refresh()
        return (model, reference, second)
    }

    @Test func seqdeckFilesTakeTheBundlePreviewNeverTheSequenceImport() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await freshModel(in: dir)
        let repository = try #require(model.repository)
        let damaged = try write("not a bundle", to: dir.appendingPathComponent("damaged.seqdeck"))
        let upper = try write("also not a bundle", to: dir.appendingPathComponent("Other.SEQDECK"))
        let fasta = try write(">One\nACGTTGCA\n", to: dir.appendingPathComponent("one.fasta"))
        #expect(BundleFile.isBundle(damaged) && BundleFile.isBundle(upper) && !BundleFile.isBundle(fasta))

        // Finder and Dock opens of a bundle show its preview; a damaged one is refused there.
        model.openExternal([damaged])
        let first = try #require(model.bundleImport)
        #expect(first.url == damaged && model.importReviewPending == nil && model.importPresentationBlocked)
        try await eventually { if case .failed = first.phase { return true }; return false }
        #expect(try await repository.records().isEmpty)
        model.endBundleImport(first)
        #expect(model.bundleImport == nil)

        // Mixed drops: sequence files are reviewed now and bundles wait their turn, in order.
        model.reviewImport([damaged, fasta, upper], destination: nil)
        #expect(model.importReviewPending?.urls == [fasta] && model.bundleImport == nil)
        #expect(model.pendingImports.map(\.urls) == [[damaged], [upper]])
        // The single clean FASTA imports directly; the first bundle follows when the library is free.
        try await eventually { model.bundleImport?.url == damaged }
        #expect(try await repository.records().map(\.name) == ["One"])
        #expect(model.pendingImports.map(\.urls) == [[upper]])
        model.endBundleImport(try #require(model.bundleImport))
        #expect(model.bundleImport?.url == upper && model.pendingImports.isEmpty)

        // A shown bundle preview holds later opens back, and other sheets hold bundles back.
        let later = try write(">Later\nTTGGCCAAGGTT\n", to: dir.appendingPathComponent("later.fasta"))
        model.openExternal([later])
        #expect(model.importReviewPending == nil && model.pendingImports.map(\.urls) == [[later]])
        model.endBundleImport(try #require(model.bundleImport))
        try await eventually { model.importReviewPending == nil && !model.busy && model.pendingImports.isEmpty }
        model.quickOpenVisible = true
        model.openExternal([damaged])
        #expect(model.bundleImport == nil && model.pendingImports.map(\.urls) == [[damaged]])
        model.quickOpenVisible = false
        model.flushPendingOpens()
        #expect(model.bundleImport?.url == damaged)
        // Replacing the library ends every bundle session.
        model.resetExchangeState()
        #expect(model.bundleImport == nil && !model.bundleExchangePresented)
    }

    @Test func bundlesImportAsNewRecordsAndUndoMovesThemToTrash() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (source, reference, second) = try await bundleSource(in: dir.appendingPathComponent("A"))

        // The active record when nothing is selected; otherwise the selection in display order.
        source.activeID = reference
        source.selection = []
        #expect(source.bundleExportTargets().map(\.id) == [reference])
        source.selection = [second, reference]
        #expect(source.bundleExportTargets().map(\.name) == ["Reference", "Second"])
        #expect(source.bundleExportTargets([second]).map(\.id) == [second] && source.canExportBundle())
        source.promptBundleExport()
        let export = try #require(source.bundleExport)
        #expect(export.recordIDs == [reference, second] && export.suggestedFilename == "SeqDeck 2 records.seqdeck")
        try await eventually { export.estimate != nil }
        #expect(export.sizeText(.head)?.hasPrefix("about ") == true && export.sizeText(.full)?.contains("versions") == true)
        #expect(!source.canExportBundle(), "one bundle sheet at a time")
        export.history = .full
        // Inside the library folder is refused before anything is written.
        await source.exportBundle(export, to: source.libraryDirectory.appendingPathComponent("inside.seqdeck"))
        guard case .failed(let refusal) = export.phase else { Issue.record("Saved inside the library"); return }
        #expect(refusal.contains("inside the SeqDeck library"))
        let url = dir.appendingPathComponent("Shared/shared.seqdeck")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        await source.exportBundle(export, to: url)
        guard case .finished(let result, let bytes) = export.phase else { Issue.record("Not exported: \(export.phase)"); return }
        #expect(result.recordCount == 2 && bytes > 0 && !source.busy && source.message.contains("Exported 2 records"))
        source.endBundleExport(export)
        #expect(source.bundleExport == nil)

        // Another library previews it, then imports both as new records in a folder.
        let target = try await freshModel(in: dir.appendingPathComponent("B"))
        let repository = try #require(target.repository)
        let incoming = try await repository.createFolder(name: "Incoming", parentID: nil)
        await target.refresh()
        target.openExternal([url])
        let session = try #require(target.bundleImport)
        try await eventually { session.phase == .ready }
        #expect(session.rows.map(\.name) == ["Reference", "Second"] && session.included.count == 2)
        #expect(session.facts?.hasPrefix("From another SeqDeck library · Full history") == true)
        #expect(session.rows[1].origin == "From Shared · original file second.fasta")
        #expect(session.rows.allSatisfy { $0.related == nil && $0.badges.isEmpty && $0.foreignPastes == nil })
        session.folderID = incoming
        await target.commitBundleImport(session)
        #expect(target.bundleImport == nil && target.error == nil && !target.busy)
        let imported = try await repository.records()
        #expect(imported.count == 2 && imported.allSatisfy { $0.folderID == incoming })
        #expect(Set(imported.map(\.id)).isDisjoint(with: [reference, second]))
        #expect(target.selection == Set(imported.map(\.id)) && Set(target.tabs.map(\.id)) == Set(imported.map(\.id)))
        #expect(target.message.hasPrefix("Imported 2 records from “shared.seqdeck” into Incoming as new records"))
        let history = RecordHistoryState(recordID: imported[0].id, repository: repository)
        await history.reload()
        #expect(history.label(try #require(history.summaries.last)) == "Imported from a SeqDeck bundle")
        let change = try libraryUndoChange(target)
        #expect(change.name == LibraryChange.bundleImportTitle && target.undoMenuTitle(redo: false) == "Undo Import Bundle")
        await target.applyLibraryUndo(change, redo: false)
        #expect(try await repository.records().isEmpty)
        #expect(try await repository.records(trash: true).count == 2)
        await target.applyLibraryUndo(try libraryUndoChange(target, redo: true), redo: true)
        #expect(try await repository.records().count == 2)

        // Importing again never merges: each record is named as copied here before, and the
        // checked one becomes another independent copy, here in the Scratchpad.
        target.openExternal([url])
        let again = try #require(target.bundleImport)
        try await eventually { again.phase == .ready }
        #expect(again.rows.allSatisfy { $0.related?.hasPrefix("Copied here before as “") == true && $0.related?.hasSuffix("Importing adds another independent copy.") == true })
        #expect(again.exactDuplicates.count == 2 && again.rows.allSatisfy { $0.badges.first?.exact == true })
        again.included = [again.rows[0].id]
        again.scratch = true
        await target.commitBundleImport(again)
        let scratch = try await repository.records(matching: LibraryQuery(scratchpad: .only))
        #expect(scratch.map(\.name) == ["Reference"])
        #expect(try await repository.records().count == 2)
        #expect(target.location == AppModel.scratchpadLocation && target.selection == [scratch[0].id])

        // The exporting library recognizes its own records.
        source.openExternal([url])
        let own = try #require(source.bundleImport)
        try await eventually { own.phase == .ready }
        #expect(own.facts?.hasPrefix("Exported from this library") == true)
        #expect(own.rows.first?.related?.hasPrefix("This is “Reference” (Repository root) in this library") == true)
        source.endBundleImport(own)
    }

    @Test func folderBundleReviewAndUndoKeepTheRecreatedFolders() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (source, reference, second) = try await bundleSource(in: dir.appendingPathComponent("A"))
        let sourceRepo = try #require(source.repository)
        let folder = try #require(source.folders.first { $0.name == "Shared" })
        _ = try await sourceRepo.createFolder(name: "Empty", parentID: folder.id)
        // The right-clicked folder determines the scope, even with a different record selected.
        source.selection = [reference]
        source.promptBundleFolderExport(folder)
        let review = try #require(source.bundleExport)
        try await eventually { review.canSave }
        #expect(review.recordIDs == [second] && review.subtree?.folders.count == 2)
        let url = dir.appendingPathComponent("folder.seqdeck")
        await source.exportBundle(review, to: url)
        guard case .finished = review.phase else { Issue.record("Folder bundle was not saved"); return }

        let target = try await freshModel(in: dir.appendingPathComponent("B"))
        let repo = try #require(target.repository)
        let incoming = try await repo.createFolder(name: "Incoming", parentID: nil)
        await target.refresh()
        target.openExternal([url])
        let session = try #require(target.bundleImport)
        try await eventually { session.phase == .ready }
        #expect(session.rows.map(\.name) == ["Second"] && !session.recreatesFolders)
        session.folderID = incoming
        session.recreateFolderPaths = true
        session.scratch = true
        #expect(!session.recreatesFolders)
        session.scratch = false
        #expect(session.recreatesFolders)
        await target.commitBundleImport(session)
        let folders = try await repo.folders()
        let shared = try #require(folders.first { $0.name == "Shared" })
        let copied = try #require(try await repo.records().first)
        #expect(shared.parentID == incoming && copied.folderID == shared.id)
        #expect(target.tabs.contains { $0.id == copied.id })
        await target.applyLibraryUndo(try libraryUndoChange(target), redo: false)
        #expect(try await repo.folders() == folders)
        #expect(try await repo.records(trash: true).map(\.id) == [copied.id])
        await target.applyLibraryUndo(try libraryUndoChange(target, redo: true), redo: true)
        #expect(try await repo.recordPlacements(ids: [copied.id]).first?.folderID == shared.id)
    }

    @Test func restoringRecordsFromABackupAddsLinkedCopiesAndKeepsTheLibrary() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, reference, second) = try await bundleSource(in: dir.appendingPathComponent("A"))
        let repository = try #require(model.repository)
        let backup = try await repository.backup()
        await model.renameRecord(id: second, name: "Second renamed")
        let restored = try await repository.createFolder(name: "Restored", parentID: nil)
        await model.refresh()

        model.previewBackupRecords(at: backup)
        let session = try #require(model.backupRecordRestore)
        #expect(model.importPresentationBlocked)
        try await eventually { session.phase == .ready }
        #expect(session.origin == "A backup of this library · 2 records" && session.included.isEmpty)
        #expect(session.rows.map(\.name) == ["Reference", "Second"])
        #expect(session.rows.map { BackupRecordRestoreSession.statusText($0.status) } == ["Identical to the library", "Library has newer changes"])
        #expect(session.rows[1].place == "In the backup: Shared")
        #expect(session.count(.changed) == 1 && session.count(.missing) == 0 && session.count(.identical) == 1)
        session.filter = .changed
        #expect(session.visibleRows.map(\.id) == [second])
        session.filter = .all
        session.search = "  REF "
        #expect(session.visibleRows.map(\.id) == [reference])
        session.search = ""
        session.included = [second]
        session.folderID = restored
        await model.commitBackupRecordRestore(session)
        #expect(model.backupRecordRestore == nil && model.error == nil && !model.busy)
        // The library keeps every record as it was; the restored copy is new and linked.
        let records = try await repository.records()
        #expect(records.count == 3 && records.contains { $0.id == second && $0.name == "Second renamed" })
        let copy = try #require(records.first { $0.folderID == restored })
        #expect(copy.name == "Second" && copy.id != second && model.selection == [copy.id])
        let link = try #require(try await repository.recordLinks(recordID: copy.id).first)
        #expect(link.kind == .backupRestore && link.sourceRecordID == second)
        #expect(model.backupRestoreOrigin(recordID: copy.id)?.file == backup.lastPathComponent && model.backupRestoreOrigin(recordID: copy.id)?.version == 1)
        let history = RecordHistoryState(recordID: copy.id, repository: repository)
        await history.loadExchangeOrigin(model: model)
        #expect(history.restoreOrigin == "Restored from backup “\(backup.lastPathComponent)”, version 1")
        let change = try libraryUndoChange(model)
        #expect(change.name == LibraryChange.backupRecordsRestoreTitle && model.undoMenuTitle(redo: false) == "Undo Restore Records from Backup")
        await model.applyLibraryUndo(change, redo: false)
        #expect(try await repository.records(trash: true).map(\.id) == [copy.id])
        #expect(try await repository.records().count == 2)

        // Another library sees every record as missing and restores them all.
        let other = try await freshModel(in: dir.appendingPathComponent("B"))
        let otherRepository = try #require(other.repository)
        other.previewBackupRecords(at: backup)
        let elsewhere = try #require(other.backupRecordRestore)
        try await eventually { elsewhere.phase == .ready }
        #expect(elsewhere.origin == "A backup of another SeqDeck library · 2 records" && elsewhere.count(.missing) == 2)
        await other.commitBackupRecordRestore(elsewhere)
        #expect(other.backupRecordRestore === elsewhere, "nothing checked, nothing restored")
        elsewhere.included = Set(elsewhere.rows.map(\.id))
        await other.commitBackupRecordRestore(elsewhere)
        #expect(Set(try await otherRepository.records().map(\.name)) == ["Reference", "Second"])

        // A file that is not a backup is refused in the sheet.
        model.previewBackupRecords(at: try write("not a backup", to: dir.appendingPathComponent("junk.sqlite")))
        let refused = try #require(model.backupRecordRestore)
        try await eventually { if case .failed = refused.phase { return true }; return false }
        model.endBackupRecordRestore(refused)
        #expect(model.backupRecordRestore == nil)
    }

    @Test func bundleSavePanelRefusesLibraryFoldersAndExistingFiles() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = dir.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library.appendingPathComponent("Backups"), withIntermediateDirectories: true)
        let guardian = ProtectedLocationPanelDelegate(protected: [library])
        #expect(throws: (any Error).self) { try guardian.panel(NSObject(), validate: library.appendingPathComponent("a.seqdeck")) }
        #expect(throws: (any Error).self) { try guardian.panel(NSObject(), validate: library.appendingPathComponent("Backups/a.seqdeck")) }
        let existing = try write("x", to: dir.appendingPathComponent("existing.seqdeck"))
        #expect(throws: (any Error).self) { try guardian.panel(NSObject(), validate: existing) }
        try guardian.panel(NSObject(), validate: dir.appendingPathComponent("new.seqdeck"))
    }
}

extension Phase4IntegrationTests {
    /// Finder routes `.seqdeck` files to SeqDeck through the type the app bundle exports.
    @Test func buildScriptDeclaresTheBundleType() throws {
        let script = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../scripts/build-app.sh").standardized, encoding: .utf8)
        #expect(script.contains("<key>UTTypeIdentifier</key><string>\(BundleFile.typeIdentifier)</string>"))
        #expect(script.contains("<key>LSItemContentTypes</key><array><string>\(BundleFile.typeIdentifier)</string></array>"))
        #expect(script.contains("<key>public.filename-extension</key><array><string>\(BundleFile.fileExtension)</string></array>"))
        #expect(script.contains("<key>LSHandlerRank</key><string>Owner</string>"))
    }
}
