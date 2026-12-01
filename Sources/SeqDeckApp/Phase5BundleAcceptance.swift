#if DEBUG
import AppKit
import SeqDeckCore

extension Phase5Acceptance {
    func folderBundles(reference: DNARecord, donor: DNARecord, in window: NSWindow) async throws {
        let source = try await repository.createFolder(name: "P5 Source Tree", parentID: nil)
        let firstTwin = try await repository.createFolder(name: "Twin", parentID: source)
        let secondTwin = try await repository.createFolder(name: "Twin", parentID: source)
        _ = try await repository.createFolder(name: "Empty Leaf", parentID: secondTwin)
        let emptyRoot = try await repository.createFolder(name: "P5 Folder Only", parentID: nil)
        _ = try await repository.createFolder(name: "Empty Child", parentID: emptyRoot)
        let flat = try await repository.createFolder(name: "Flat Destination", parentID: nil)
        let partial = try await repository.createFolder(name: "Partial Destination", parentID: nil)
        let full = try await repository.createFolder(name: "Full Destination", parentID: nil)
        let folderDestination = try await repository.createFolder(name: "Folder Destination", parentID: nil)
        let legacy = try await repository.createFolder(name: "Legacy Destination", parentID: nil)
        try await repository.moveRecords(ids: [reference.id], toFolderID: firstTwin)
        try await repository.moveRecords(ids: [donor.id], toFolderID: secondTwin)
        _ = try await repository.setNotes(recordID: reference.id, notes: "Synthetic history for bundle mode test", expectedCurrentVersionID: reference.versionID)
        let unrelated = try await repository.importSequences(urls: [try fixture("Unrelated.fasta", ">Unrelated selected record\nTTAAGGCCTT\n")], folderID: nil)[0]
        model.browserVisible = true
        model.location = "all"
        await model.refresh()
        model.selection = [unrelated]
        let originalIDs = Set(try await libraryRecords().map(\.id))
        let originalFolders = try await repository.folders()

        let beforeCancel = try await sidebarExport("P5 Source Tree", in: window)
        let sourceIDs: Set<String> = [reference.id, donor.id]
        try driver.require(Set(beforeCancel.recordIDs) == sourceIDs && beforeCancel.subtree?.folders.count == 4,
                           "The sidebar subtree targets both twin records and the empty leaf while an unrelated record is selected")
        let exportCancel = try await sheet(window, "Subtree export before cancellation")
        try driver.capture("B01-Subtree-Export-Cancel")
        try await key(53, in: exportCancel)
        try await closed(window)
        let afterCancel = Set(try await libraryRecords().map(\.id))
        try driver.require(model.bundleExport == nil && afterCancel == originalIDs, "Escape cancels subtree export with the library intact")
        try driver.require(try await repository.folders() == originalFolders, "Export cancellation preserves the original folders")

        let head = try await sidebarExport("P5 Source Tree", in: window)
        let headSheet = try await sheet(window, "Head export options")
        try driver.require(head.history == .head, "Current versions is selected by default")
        let headURL = driver.output.appendingPathComponent("Head.seqdeck")
        try await rejectBundleDestinations(head, in: headSheet)
        try await finishBundleExport(head, to: headURL, in: headSheet, parent: window)
        let headPreview = try await repository.previewBundle(at: headURL)
        try driver.require(headPreview.folderCount == 4 && headPreview.history == .head && headPreview.versionCount == 2,
                           "Head export retains both records, the twin folder identities and empty leaf")

        let history = try await sidebarExport("P5 Source Tree", in: window)
        let historySheet = try await sheet(window, "Full history export options")
        try await click("Full history", in: historySheet)
        try driver.require(history.history == .full, "Mounted Full history radio option selects the full mode")
        let fullURL = driver.output.appendingPathComponent("Full.seqdeck")
        try await finishBundleExport(history, to: fullURL, in: historySheet, parent: window)
        let historyPreview = try await repository.previewBundle(at: fullURL)
        try driver.require(historyPreview.folderCount == 4 && historyPreview.history == .full && historyPreview.versionCount == 3,
                           "Full history exports both records and the additional Notes version")
        try driver.require(Set(try await libraryRecords().map(\.id)) == originalIDs, "Both exports preserve the original library records")

        let flatState = try await openBundle(headURL, destination: flat, in: window)
        try driver.require(!flatState.session.recreateFolderPaths && !flatState.session.scratch, "Flattened import is the default in the mounted review")
        try driver.capture("B03-Flat-Default")
        let flatCopies = try await confirmFolderImport(flatState.window, parent: window)
        try driver.require(flatCopies.count == 2 && flatCopies.allSatisfy { $0.folderID == flat }, "Default import puts both records directly into the chosen folder")
        try driver.require(try await children(flat).isEmpty, "Flat import creates no folder paths")

        let partialState = try await openBundle(headURL, destination: partial, in: window)
        try await includeOnly(reference.id, in: partialState.window, session: partialState.session)
        try await click("Recreate folder paths", in: partialState.window)
        try driver.require(partialState.session.included == [reference.id] && partialState.session.recreatesFolders,
                           "Mounted checkbox selects one record and enables folder recreation")
        try driver.capture("B04-Recreate-Partial")
        let partialCopies = try await confirmFolderImport(partialState.window, parent: window)
        let partialRoot = try requireValue(try await children(partial).first, "Partial subtree root")
        let partialTwins = try await children(partialRoot.id)
        try driver.require(partialCopies.count == 1 && partialTwins.count == 1
            && partialCopies.first?.folderID == partialTwins.first?.id, "Partial recreation builds only the selected record's ancestor path")
        try driver.require(try await children(partialTwins[0].id).isEmpty, "Partial recreation leaves out the unrelated empty branch")

        let fullState = try await openBundle(fullURL, destination: full, in: window)
        try await click("Recreate folder paths", in: fullState.window)
        try driver.require(fullState.session.recreatesFolders && fullState.session.included.count == 2, "Full selection has both records checked and recreation enabled")
        try driver.capture("B05-Recreate-Full")
        let fullCopies = try await confirmFolderImport(fullState.window, parent: window)
        let fullRoot = try requireValue(try await children(full).first, "Full subtree root")
        let fullTwins = try await children(fullRoot.id)
        try driver.require(fullTwins.count == 2 && fullTwins.allSatisfy { $0.name == "Twin" }
            && Set(fullCopies.compactMap(\.folderID)) == Set(fullTwins.map(\.id)),
            "Recreation keeps same-named siblings distinct and assigns each record its own folder")
        let fullFolders = try await repository.folders()
        try driver.require(fullFolders.filter { $0.name == "Empty Leaf" && fullTwins.map(\.id).contains($0.parentID ?? "") }.count == 1,
                           "Full selection retains the empty folder")
        try await checkFolderImportUndo(fullCopies, folders: fullFolders, in: window)

        let scratch = try await openBundle(headURL, destination: flat, in: window)
        try await click("Recreate folder paths", in: scratch.window)
        try await click("Import into Scratchpad", in: scratch.window)
        try driver.require(scratch.session.scratch && !scratch.session.recreatesFolders, "Scratchpad selection disables path recreation")
        try driver.capture("B06-Scratchpad-Import")
        let scratchCopies = try await confirmFolderImport(scratch.window, parent: window)
        try driver.require(scratchCopies.count == 2 && scratchCopies.allSatisfy { $0.isScratch && $0.folderID == nil },
                           "Scratchpad import stores both records in the Scratchpad outside folders")
        try driver.require(try await repository.folders() == fullFolders, "Scratchpad import adds no recreated folders")

        model.location = "all"
        await model.refresh()
        let foldersSession = try await sidebarExport("P5 Folder Only", in: window)
        let foldersExport = try await sheet(window, "Folder-only export options")
        try driver.require(foldersSession.recordIDs.isEmpty && foldersSession.subtree?.folders.count == 2,
                           "Folder-only export is offered with the whole empty subtree")
        try driver.require(!driver.hasText("Full history", in: foldersExport), "Folder-only export hides version choices")
        let foldersURL = driver.output.appendingPathComponent("Only-Folders.seqdeck")
        try await finishBundleExport(foldersSession, to: foldersURL, in: foldersExport, parent: window)
        let justFolders = try await openBundle(foldersURL, destination: folderDestination, in: window)
        try driver.require(justFolders.session.folderOnly && !justFolders.session.hasSelection, "Folder-only import starts disabled before Recreate paths")
        try await key(36, in: justFolders.window)
        try driver.require(window.attachedSheet === justFolders.window && justFolders.session.phase == .ready, "Return cannot start the disabled folder-only import")
        try await click("Recreate folder paths", in: justFolders.window)
        try driver.require(justFolders.session.hasSelection && justFolders.session.recreatesFolders, "Recreate paths enables the folder-only Import button")
        try driver.capture("B07-Folder-Only")
        let nonexistentCopies = try await confirmFolderImport(justFolders.window, parent: window)
        let folderOnlyChild = try requireValue(try await children(folderDestination).first, "New folder-only root")
        let grandchildren = try await children(folderOnlyChild.id)
        try driver.require(nonexistentCopies.isEmpty && grandchildren.map(\.name) == ["Empty Child"], "Confirmed folder-only import adds both empty folders")

        let legacyURL = try await makeLegacyBundle(from: headURL)
        let labelOnly = try await openBundle(legacyURL, destination: legacy, in: window)
        try driver.require(labelOnly.session.preview?.folderCount == 0
            && labelOnly.session.preview?.warnings.contains(where: { $0.contains("folder labels only") }) == true,
            "The v1 review explains that its folder labels are display-only")
        try await wait("Legacy label-only warning is displayed") { self.driver.hasText("folder labels only", in: labelOnly.window) }
        try driver.require(!driver.hasText("Recreate folder paths", in: labelOnly.window), "Legacy v1 review offers no folder recreation switch")
        try driver.capture("B08-Legacy-Folder-Labels")
        let legacyCopies = try await confirmFolderImport(labelOnly.window, parent: window)
        try driver.require(legacyCopies.count == 2 && legacyCopies.allSatisfy { $0.folderID == legacy }, "Legacy bundle imports flat into the captured destination")
        try driver.require(try await children(legacy).isEmpty, "Legacy labels create no folders")

        let malformed = try fixture("Malformed.seqdeck", "Deliberately malformed isolated bundle\n")
        let beforeMalformed = Set(try await libraryRecords().map(\.id))
        let beforeMalformedFolders = try await repository.folders()
        model.openExternal([malformed])
        let failed = try await sheet(window, "Malformed bundle review")
        try await wait("Malformed bundle reaches the failure view") { if case .failed? = self.model.bundleImport?.phase { return true }; return false }
        try driver.require(model.bundleImport?.preview == nil && model.bundleImport?.hasSelection == false, "Malformed input exposes no importable preview")
        try driver.capture("B09-Malformed-Bundle")
        try await key(36, in: failed)
        try driver.require(window.attachedSheet === failed, "Return cannot start an import from the malformed bundle sheet")
        try await key(53, in: failed)
        try await closed(window)
        try driver.require(Set(try await libraryRecords().map(\.id)) == beforeMalformed, "Malformed input changes no records")
        try driver.require(try await repository.folders() == beforeMalformedFolders, "Malformed input changes no folders")
    }

    private func sidebarExport(_ name: String, in window: NSWindow) async throws -> BundleExportSession {
        try await driver.focus(window)
        try await driver.pause()
        let outlines = driver.views(NSOutlineView.self, in: window)
        let frame = try requireValue(sidebarFrame(name, in: window, outlines: outlines),
            "Sidebar folder \(name) is mounted. Outline row counts: \(outlines.map(\.numberOfRows)).")
        try trackMenuAction("Export Folder as SeqDeck Bundle…") {
            try mouse(in: window, location: CGPoint(x: frame.midX, y: frame.midY), right: true)
        }
        try await wait("The sidebar command loads its subtree") { self.model.bundleExport?.subtree != nil }
        return try requireValue(model.bundleExport, "Bundle sidebar export")
    }

    private func sidebarFrame(_ name: String, in window: NSWindow, outlines: [NSOutlineView]) -> NSRect? {
        if let frame = driver.accessibilityFrame(name, in: window), frame.midX < 300 { return frame }
        for outline in outlines where outline.convert(outline.bounds, to: nil).minX < 10 {
            if let rows = driver.attribute(outline, "accessibilityRows") as? [Any],
               let element = rows.flatMap({ driver.nodes($0) }).first(where: { driver.label($0).contains(name) }),
               let frame = accessibilityFrame(of: element, in: window) { return frame }
            for row in 0..<outline.numberOfRows {
                if let view = outline.view(atColumn: 0, row: row, makeIfNecessary: false),
                   driver.nodes(view).contains(where: { driver.label($0).contains(name) }) {
                    return outline.convert(outline.rect(ofRow: row), to: nil)
                }
            }
            // The fresh sidebar uses collapsed root rows under its two standard sections.
            // Confirm the complete rendered row count before mapping a fixture root by order.
            let roots = model.folders.filter { $0.parentID == nil }
            if outline.numberOfRows == roots.count + 7, let index = roots.firstIndex(where: { $0.name == name }) {
                return outline.convert(outline.rect(ofRow: index + 7), to: nil)
            }
        }
        return nil
    }

    private func includeOnly(_ recordID: String, in sheet: NSWindow, session: BundleImportSession) async throws {
        try await driver.pause()
        let row = try requireValue(session.rows.firstIndex(where: { $0.id == recordID }), "Record selection row index")
        let table = try requireValue(driver.views(NSTableView.self, in: sheet).first { $0.numberOfRows == session.rows.count },
                                     "Mounted bundle record table")
        let frame = table.convert(table.rect(ofRow: row), to: nil)
        try trackMenuAction("Include Only This Record") {
            try mouse(in: sheet, location: CGPoint(x: frame.minX + frame.width / 3, y: frame.midY), right: true)
        }
        try await wait("Row menu kept only the requested record checked") { session.included == [recordID] }
    }

    private func rejectBundleDestinations(_ session: BundleExportSession, in sheet: NSWindow) async throws {
        let unsafe = model.libraryDirectory.appendingPathComponent("Refuse.seqdeck")
        let existing = try fixture("Existing.seqdeck", "Existing fixture bytes")
        let existingBytes = try Data(contentsOf: existing)
        let guardian = ProtectedLocationPanelDelegate(protected: [model.libraryDirectory, model.backupDirectory])
        for path in [unsafe, model.backupDirectory.appendingPathComponent("Refuse.seqdeck"), existing] {
            var rejected = false
            do { try guardian.panel(NSObject(), validate: path) } catch { rejected = true }
            try driver.require(rejected, "The native save-panel delegate refuses \(path.deletingLastPathComponent().lastPathComponent)/\(path.lastPathComponent)")
        }
        await model.exportBundle(session, to: unsafe)
        try driver.require({ if case .failed = session.phase { return true }; return false }(), "The export worker also rejects the protected destination")
        try await wait("Export refusal is shown in the mounted options sheet") { self.driver.hasText("The bundle was not saved.", in: sheet) }
        try driver.capture("B02-Protected-Destination-Refusal")
        await model.exportBundle(session, to: existing)
        try driver.require({ if case .failed = session.phase { return true }; return false }(), "The export worker refuses an existing output")
        try driver.require(!FileManager.default.fileExists(atPath: unsafe.path) && Data(contentsOf: existing) == existingBytes,
                           "The rejected writes leave both destinations intact")
    }

    private func finishBundleExport(_ session: BundleExportSession, to url: URL, in sheet: NSWindow, parent: NSWindow) async throws {
        // Native picker service can block in a SwiftPM debug executable. The real mounted options
        // and completion sheet are exercised, with the accepted path supplied at the picker boundary.
        await model.exportBundle(session, to: url)
        try await press("Done", in: sheet)
        try await closed(parent)
    }

    private func openBundle(_ url: URL, destination: String, in window: NSWindow) async throws -> (window: NSWindow, session: BundleImportSession) {
        model.location = destination
        await model.refresh()
        model.openExternal([url])
        let review = try await sheet(window, "Bundle review \(url.lastPathComponent)")
        try await wait("Bundle validation finished") { self.model.bundleImport?.phase == .ready }
        return (review, try requireValue(model.bundleImport, "Mounted bundle review"))
    }

    private func confirmFolderImport(_ review: NSWindow, parent: NSWindow) async throws -> [RecordSummary] {
        let before = Set(try await libraryRecords().map(\.id))
        try await key(36, in: review)
        try await closed(parent)
        return try await libraryRecords().filter { !before.contains($0.id) }
    }

    private func children(_ id: String) async throws -> [Folder] {
        try await repository.folders().filter { $0.parentID == id }
    }

    private func checkFolderImportUndo(_ records: [RecordSummary], folders: [Folder], in window: NSWindow) async throws {
        try await key(6, command, in: window)
        for _ in 0..<120 {
            if try await repository.records(trash: true).filter({ row in records.contains { $0.id == row.id } }).count == records.count { break }
            try await driver.pause(25)
        }
        let trashed = try await repository.records(trash: true)
        try driver.require(records.allSatisfy { expected in trashed.contains { $0.id == expected.id && $0.folderID == expected.folderID } },
                           "Command-Z puts the imported records in Trash with their original recreated folder IDs")
        try driver.require(try await repository.folders() == folders, "Undo leaves the recreated folder tree in place")
        try await key(6, shiftCommand, in: window)
        for _ in 0..<120 {
            if try await libraryRecords().filter({ row in records.contains { $0.id == row.id } }).count == records.count { break }
            try await driver.pause(25)
        }
        let restored = try await libraryRecords()
        try driver.require(records.allSatisfy { expected in restored.contains { $0.id == expected.id && $0.folderID == expected.folderID } },
                           "Redo restores the same record IDs to both recreated siblings")
    }

    private func makeLegacyBundle(from current: URL) async throws -> URL {
        let url = driver.output.appendingPathComponent("Legacy-Labels.seqdeck")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-c", """
            import sqlite3, sys
            from contextlib import closing
            from pathlib import Path
            with closing(sqlite3.connect(sys.argv[2])) as db:
                db.executescript(Path('Fixtures/released-bundle-v1.sql').read_text())
                db.execute('ATTACH DATABASE ? AS current', (sys.argv[1],))
                with db:
                    db.execute("INSERT INTO bundle_info SELECT key, value FROM current.bundle_info WHERE key != 'subtree_root_id'")
                    db.execute("UPDATE bundle_info SET value = '1' WHERE key = 'format'")
                    db.execute("INSERT INTO imports SELECT * FROM current.imports")
                    db.execute("INSERT INTO bundle_records SELECT id, import_id, created_at, ?, scratch, head_version_id FROM current.bundle_records", ('["Old Parent","Old Child"]',))
                    for table in ('record_versions', 'version_features'):
                        db.execute(f'INSERT INTO {table} SELECT * FROM current.{table}')
            """, current.path, url.path]
        try process.run()
        await Task.detached { process.waitUntilExit() }.value
        try driver.require(process.terminationStatus == 0, "Seeded the frozen v1 format with synthetic label-only records")
        return url
    }
}
#endif
