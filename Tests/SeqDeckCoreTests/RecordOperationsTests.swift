import Foundation
import Testing
@testable import SeqDeckCore

extension RepositoryTests {
    func validateLibrary() throws { try RepositorySnapshots.validate(SQLite(path: databaseURL.path)) }

    func operationCount(_ versionID: String) throws -> Int {
        try SQLite(path: databaseURL.path).query("SELECT count(*) AS n FROM version_operations WHERE version_id = ?", [.text(versionID)])[0].int("n")
    }

    // MARK: Notes

    @Test func notesAreVersionedProjectedSearchableAndUndoable() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importFASTA(urls: [file(">Notes record\nACGTACGT\n")], folderID: nil)[0]
        let initial = try await repo.record(id: id)
        let text = "Line one\n\tindented  Ω line two\n"
        let versionID = try #require(try await repo.setNotes(recordID: id, notes: text, expectedCurrentVersionID: initial.versionID))
        let version = try await repo.version(id: versionID)
        #expect(version.kind == .notes && version.number == 2 && version.content.notes == text)
        #expect(version.sha256 == initial.sha256 && version.content.features == initial.features)
        #expect(try await repo.record(id: id).notes == text)
        #expect(try operationCount(versionID) == 0)
        let projection = try SQLite(path: databaseURL.path).query("SELECT notes, sha256 FROM record_notes WHERE record_id = ?", [.text(id)])
        #expect(projection.count == 1 && projection[0].string("notes") == text && projection[0].string("sha256") == Repository.digest(Data(text.utf8)))
        let diff = VersionDiff.compare(try await repo.version(id: initial.versionID).content, version.content)
        #expect(diff.notes?.old == nil && diff.notes?.new == text && !diff.isEmpty && !diff.dnaChanged)
        #expect(try await repo.records(matching: LibraryQuery(text: "indented  Ω", allText: true)).map(\.id) == [id])
        #expect(try await repo.records(matching: LibraryQuery(text: "indented  Ω")).isEmpty)
        // No-ops, stale baselines, NUL and Trash append nothing.
        #expect(try await repo.setNotes(recordID: id, notes: text, expectedCurrentVersionID: versionID) == nil)
        await #expect(throws: (any Error).self) { try await repo.setNotes(recordID: id, notes: "Stale", expectedCurrentVersionID: initial.versionID) }
        await #expect(throws: (any Error).self) { try await repo.setNotes(recordID: id, notes: "Bad\u{0}", expectedCurrentVersionID: versionID) }
        #expect(try await repo.versionIDs(recordID: id).count == 2)
        // Undo appends an `undo` version reproducing the earlier content; redo reproduces the later one.
        #expect(try await repo.contentUndoState(recordID: id).undo == "Edit Notes")
        try await repo.undoContent(recordID: id)
        let undone = try await repo.version(id: repo.record(id: id).versionID)
        let initialContent = try await repo.version(id: initial.versionID).content
        #expect(undone.kind == .undo && undone.content == initialContent)
        #expect(try await repo.versionOperation(versionID: undone.id) == .undo(ContentStep(reproduces: initial.versionID, before: initial.versionID, after: versionID)))
        #expect(try await repo.record(id: id).notes == nil)
        #expect(try SQLite(path: databaseURL.path).query("SELECT * FROM record_notes").isEmpty)
        try await repo.redoContent(recordID: id)
        let redone = try await repo.version(id: repo.record(id: id).versionID)
        #expect(redone.kind == .redo && redone.content == version.content)
        // Clearing stores no notes and no projection row.
        let cleared = try #require(try await repo.setNotes(recordID: id, notes: "", expectedCurrentVersionID: redone.id))
        #expect(try await repo.version(id: cleared).content.notes == nil)
        #expect(try await repo.record(id: id).notes == nil)
        #expect(try SQLite(path: databaseURL.path).query("SELECT * FROM record_notes").isEmpty)
        // Renaming keeps the notes (a rename copies every field it does not own).
        _ = try await repo.setNotes(recordID: id, notes: "Kept through rename", expectedCurrentVersionID: cleared)
        try await repo.renameRecord(id: id, name: "Renamed notes record")
        #expect(try await repo.record(id: id).notes == "Kept through rename")
        try await repo.undoContent(recordID: id)
        #expect(try await repo.record(id: id).notes == nil)
        #expect(try await repo.record(id: id).summary.name == "Renamed notes record")
        try validateLibrary()
        #expect(try await repo.integrityCheck() == "ok")
    }

    // MARK: Topology

    @Test func setTopologyBlocksOriginSitesUntilRemovedAndUndoRestoresThem() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importSequences(urls: [file(">Topology record\nACGTACGTACGT\n")], folderID: nil, declaredTopology: .circular)[0]
        let site = try AnnotationForms.newFeature(type: "misc_feature", label: "Origin site", location: "12^1", length: 12)
        let join = try AnnotationForms.newFeature(type: "misc_feature", label: "Across origin", location: "join(10..12,1..2)", length: 12)
        let plain = try AnnotationForms.newFeature(type: "gene", label: "Plain", location: "3..6", length: 12)
        _ = try await repo.commitAnnotations(baseline: repo.annotationSnapshot(recordID: id), features: [site, join, plain], name: "Add")
        let annotated = try await repo.record(id: id)
        let content = try await repo.version(id: annotated.versionID).content
        let review = TopologyChange.review(content, to: .linear)
        #expect(review.blocked.map(\.id) == [site.id] && review.originJoins.map(\.id) == [join.id])
        #expect(TopologyChange.review(content, to: .unknown).blocked.map(\.id) == [site.id])
        #expect(TopologyChange.review(content, to: .circular).blocked.isEmpty)
        do {
            _ = try await repo.setTopology(recordID: id, to: .linear, expectedCurrentVersionID: annotated.versionID)
            Issue.record("An origin site must block a linear topology")
        } catch let error as BlockedFeaturesError {
            #expect(error.features.map(\.id) == [site.id] && error.reasons == [.originSiteNeedsCircular])
            #expect(error.localizedDescription.contains("Origin site"))
        }
        await #expect(throws: (any Error).self) {
            try await repo.setTopology(recordID: id, to: .linear, expectedCurrentVersionID: annotated.versionID, removing: [site.id, plain.id])
        }
        #expect(try await repo.versionIDs(recordID: id).count == 2)
        #expect(try await repo.setTopology(recordID: id, to: .circular, expectedCurrentVersionID: annotated.versionID) == nil)
        let linearID = try #require(try await repo.setTopology(recordID: id, to: .linear, expectedCurrentVersionID: annotated.versionID, removing: [site.id]))
        let linear = try await repo.version(id: linearID)
        #expect(linear.kind == .setTopology && linear.content.topology == .linear && linear.content.bases == annotated.bases)
        // Coordinates never change: the origin-spanning join keeps its exact spelling.
        #expect(linear.content.features.map(\.id) == [join.id, plain.id] && linear.content.features.map(\.ordinal) == [0, 1])
        #expect(linear.content.features[0].rawLocation == "join(10..12,1..2)" && linear.content.features[1] == annotated.features[2].replacing(ordinal: 1))
        #expect(try await repo.versionOperation(versionID: linearID) == .setTopology(TopologyOperation(from: .circular, to: .linear, removedFeatureIDs: [site.id])))
        #expect(try await repo.record(id: id).topology == .linear)
        #expect(try await repo.record(id: id).summary.topology == .linear)
        try validateLibrary()
        try await repo.undoContent(recordID: id)
        let undone = try await repo.record(id: id)
        #expect(undone.topology == .circular && undone.features == annotated.features)
        try await repo.redoContent(recordID: id)
        #expect(try await repo.record(id: id).features.map(\.id) == [join.id, plain.id])
        // Back to circular needs nothing removed.
        let circularID = try #require(try await repo.setTopology(recordID: id, to: .circular, expectedCurrentVersionID: repo.record(id: id).versionID))
        #expect(try await repo.version(id: circularID).content.features.map(\.id) == [join.id, plain.id])
        await #expect(throws: (any Error).self) { try await repo.setTopology(recordID: id, to: .unknown, expectedCurrentVersionID: linearID) }
        try validateLibrary()
    }

    @Test func importDeclaresTopologyOnlyForFASTAAndRecordsIt() async throws {
        let repo = try Repository(url: databaseURL)
        let fasta = try file("declared.fasta", ">Declared\nACGTACGT\n")
        let ids = try await repo.importSequences(urls: [fasta, genbank()], folderID: nil, declaredTopology: .linear)
        let declared = try await repo.record(id: ids[0]), genBank = try await repo.record(id: ids[1])
        #expect(declared.topology == .linear && genBank.topology == .circular)
        #expect(try await repo.versionOperation(versionID: declared.versionID) == .imported(ImportOrigin(source: .file, declaredTopology: .linear)))
        #expect(try await repo.versionOperation(versionID: genBank.versionID) == nil)
        #expect(try await repo.originalSource(recordID: ids[0]).bytes == Data(contentsOf: fasta))
        let plain = try await repo.importSequences(urls: [fasta], folderID: nil)[0]
        #expect(try await repo.record(id: plain).topology == .unknown)
        #expect(try await repo.versionOperation(versionID: repo.record(id: plain).versionID) == nil)
        let preview = try await repo.previewImport(urls: [fasta])
        let previewed = try await repo.importSequences(preview, folderID: nil, declaredTopology: .circular)[0]
        #expect(try await repo.record(id: previewed).topology == .circular)
        try validateLibrary()
    }

    // MARK: Paste

    @Test func pastedTextParsesStrictlyAndKeepsExactBytes() async throws {
        let raw = "  1 acgtnr yswk\r\n 13 mbdhv\tACGT  \n"
        let pasted = try PastedText.parse(raw)
        #expect(pasted.format == .raw && pasted.items.map(\.length) == [19] && pasted.removedDigits == 3 && pasted.removedWhitespace == 11)
        for invalid in ["ACGU", "AC-GT", "ACGT*", "", "  \n", "123", "AC💥GT", "ACGTΩ"] {
            #expect(throws: (any Error).self, "\(invalid)") { try PastedText.parse(invalid) }
        }
        do { _ = try PastedText.parse("ACGTU-x"); Issue.record("Must refuse") }
        catch { #expect(error.localizedDescription.contains("‘U’ at 5") && error.localizedDescription.contains("‘-’ at 6")) }
        #expect(try PastedText.parse(">one\nACGT\n>two\nGG\n").items.map(\.name) == ["one", "two"])
        let repo = try Repository(url: databaseURL)
        let folder = try await repo.createFolder(name: "Pasted", parentID: nil)
        let id = try await repo.createRecords(pastedText: raw, name: "My pasted construct", declaredTopology: .circular, folderID: folder)[0]
        let record = try await repo.record(id: id)
        #expect(record.bases == "ACGTNRYSWKMBDHVACGT" && record.topology == .circular && record.summary.name == "My pasted construct")
        #expect(record.summary.folderID == folder && record.summary.sourceName == "Pasted text")
        let source = try await repo.originalSource(recordID: id)
        #expect(source.filename == "Pasted text" && source.bytes == Data(raw.utf8))
        #expect(try await repo.version(id: record.versionID).kind == .imported)
        #expect(try await repo.versionOperation(versionID: record.versionID) == .imported(ImportOrigin(source: .pastedText, declaredTopology: .circular)))
        let unnamed = try await repo.createRecords(pastedText: "ACGT", folderID: nil)[0]
        #expect(try await repo.record(id: unnamed).summary.name == "Pasted sequence")
        #expect(try await repo.record(id: unnamed).topology == .unknown)
        #expect(try await repo.versionOperation(versionID: repo.record(id: unnamed).versionID) == .imported(ImportOrigin(source: .pastedText, declaredTopology: nil)))
        let multi = try await repo.createRecords(pastedText: ">alpha\nACGT\n>beta\nGGCC\n", folderID: nil)
        #expect(try await multi.asyncMap { try await repo.record(id: $0).summary.name } == ["alpha", "beta"])
        let gb = try String(contentsOf: genbank(), encoding: .utf8)
        let pastedGenBank = try await repo.createRecords(pastedText: gb, folderID: nil)[0]
        #expect(try await repo.record(id: pastedGenBank).topology == .circular)
        #expect(try await repo.record(id: pastedGenBank).features.count > 5)
        let importsBefore = try SQLite(path: databaseURL.path).query("SELECT count(*) AS n FROM imports")[0].int("n")
        await #expect(throws: (any Error).self) { try await repo.createRecords(pastedText: ">a\nAC\n>b\nGT\n", name: "One name", folderID: nil) }
        await #expect(throws: (any Error).self) { try await repo.createRecords(pastedText: gb, declaredTopology: .linear, folderID: nil) }
        await #expect(throws: (any Error).self) { try await repo.createRecords(pastedText: "ACGT", folderID: UUID().uuidString) }
        await #expect(throws: (any Error).self) { try await repo.createRecords(pastedText: "ACGT", folderID: folder, scratch: true) }
        await #expect(throws: (any Error).self) { try await repo.createRecords(pastedText: "ACGT", name: "  ", folderID: nil) }
        #expect(try SQLite(path: databaseURL.path).query("SELECT count(*) AS n FROM imports")[0].int("n") == importsBefore)
        // Library undo of a creation moves the new record to Trash; redo restores it.
        let placements = try await repo.recordPlacements(ids: [id])
        let change = LibraryChange.creation(LibraryChange.pasteTitle, placements: placements)
        try await repo.applyPlacements(change.before, expecting: change.after)
        #expect(try await repo.record(id: id).summary.deletedAt != nil)
        try await repo.applyPlacements(change.after, expecting: change.before)
        #expect(try await repo.record(id: id).summary.deletedAt == nil)
        try validateLibrary()
    }

    // MARK: Duplicate

    @Test func duplicateCopiesContentWithNewIdentitiesAndSharedImport() async throws {
        let repo = try Repository(url: databaseURL)
        let folder = try await repo.createFolder(name: "Copies", parentID: nil)
        let id = try await repo.importSequences(urls: [genbank()], folderID: nil)[0]
        let first = try await repo.record(id: id)
        _ = try await repo.setNotes(recordID: id, notes: "Source notes", expectedCurrentVersionID: first.versionID)
        let source = try await repo.record(id: id)
        let sourceVersion = try await repo.version(id: source.versionID)
        let copy = try await repo.duplicateRecord(id: id, name: "  Copy of plasmid  ", folderID: folder)
        let duplicate = try await repo.record(id: copy)
        let version = try await repo.version(id: duplicate.versionID)
        #expect(copy != id && duplicate.summary.name == "Copy of plasmid" && duplicate.summary.folderID == folder)
        #expect(version.kind == .duplicate && version.number == 1 && version.predecessorID == nil)
        #expect(duplicate.bases == source.bases && duplicate.topology == source.topology && duplicate.metadata == source.metadata)
        #expect(duplicate.notes == "Source notes" && duplicate.originalHeader == source.originalHeader)
        #expect(duplicate.features.count == source.features.count)
        #expect(Set(duplicate.features.map(\.id)).isDisjoint(with: source.features.map(\.id)))
        for (new, old) in zip(duplicate.features, source.features) {
            #expect(new.rawLocation == old.rawLocation && new.location == old.location && new.qualifiers == old.qualifiers)
            #expect(new.provenance == old.provenance && new.ordinal == old.ordinal && new.type == old.type)
        }
        guard case .duplicate(let operation)? = try await repo.versionOperation(versionID: version.id) else { Issue.record("Missing duplicate record"); return }
        #expect(operation.sourceRecordID == id && operation.sourceVersionID == source.versionID)
        #expect(operation.sourceContentSHA256 == sourceVersion.contentSHA256 && operation.sourceName == source.summary.name)
        #expect(Set(operation.featureIDs.keys) == Set(duplicate.features.map(\.id)) && Set(operation.featureIDs.values) == Set(source.features.map(\.id)))
        let links = try await repo.recordLinks(recordID: copy)
        #expect(links.count == 1 && links[0].kind == .duplicate && links[0].versionID == version.id && links[0].sourceRecordID == id)
        #expect(links[0].sourceVersionID == source.versionID && links[0].sourceContentSHA256 == sourceVersion.contentSHA256)
        #expect(try await links[0].sourceLibraryID == repo.libraryIdentity())
        #expect(links[0].sourceFileSHA256 == nil)
        // The one immutable original import is shared, not copied.
        #expect(try await repo.sequenceRecord(id: copy).importID == repo.sequenceRecord(id: id).importID)
        #expect(try await repo.originalSource(recordID: copy).bytes == repo.originalSource(recordID: id).bytes)
        #expect(try SQLite(path: databaseURL.path).query("SELECT count(*) AS n FROM imports")[0].int("n") == 1)
        // The source is unchanged, and editing the copy never touches it.
        #expect(try await repo.versionIDs(recordID: id).count == 2)
        _ = try await repo.saveAnnotation(baseline: repo.annotationSnapshot(recordID: copy), featureID: duplicate.features[1].id,
                                          edit: AnnotationEdit(type: duplicate.features[1].type, label: "Copy only"))
        #expect(try await repo.record(id: id).features == source.features)
        // A historical version can be duplicated, into the Scratchpad.
        let historical = try await repo.duplicateRecord(id: id, versionID: first.versionID, name: "From version 1", folderID: nil, scratch: true)
        #expect(try await repo.record(id: historical).notes == nil)
        #expect(try await repo.record(id: historical).summary.isScratch)
        let foreign = try await repo.record(id: copy).versionID
        let before = try SQLite(path: databaseURL.path).query("SELECT count(*) AS n FROM records")[0].int("n")
        await #expect(throws: (any Error).self) { try await repo.duplicateRecord(id: id, versionID: foreign, name: "Foreign", folderID: nil) }
        await #expect(throws: (any Error).self) { try await repo.duplicateRecord(id: id, name: "Missing folder", folderID: UUID().uuidString) }
        await #expect(throws: (any Error).self) { try await repo.duplicateRecord(id: id, name: "Both", folderID: folder, scratch: true) }
        await #expect(throws: (any Error).self) { try await repo.duplicateRecord(id: UUID().uuidString, name: "Missing", folderID: nil) }
        await #expect(throws: (any Error).self) { try await repo.duplicateRecord(id: id, name: "\n", folderID: nil) }
        #expect(try SQLite(path: databaseURL.path).query("SELECT count(*) AS n FROM records")[0].int("n") == before)
        try validateLibrary()
        #expect(try await repo.integrityCheck() == "ok")
    }

    // MARK: Scratchpad

    @Test func scratchpadRecordsAreHiddenByDefaultDiscardedToTrashAndPromoted() async throws {
        let repo = try Repository(url: databaseURL)
        let folder = try await repo.createFolder(name: "Promoted", parentID: nil)
        let kept = try await repo.importFASTA(urls: [file(">Library record\nACGT\n")], folderID: nil)[0]
        let scratch = try await repo.importSequences(urls: [file("scratch.fasta", ">Scratch one\nACGT\n>Scratch two\nGGCC\n")], folderID: nil, scratch: true)
        await #expect(throws: (any Error).self) { try await repo.importSequences(urls: [self.file(">x\nA\n")], folderID: folder, scratch: true) }
        #expect(try await repo.records().map(\.id) == [kept])
        #expect(try await repo.records(matching: LibraryQuery(rootOnly: true)).map(\.id) == [kept])
        #expect(try await Set(repo.records(matching: LibraryQuery(scratchpad: .only)).map(\.id)) == Set(scratch))
        #expect(try await repo.records(matching: LibraryQuery(scratchpad: .included)).count == 3)
        #expect(try await repo.records(matching: LibraryQuery(text: "Scratch one")).isEmpty)
        #expect(try await repo.records(matching: LibraryQuery(text: "Scratchpad", scratchpad: .included)).count == 2)
        let summary = try await repo.record(id: scratch[0]).summary
        #expect(summary.isScratch && summary.folderPath == "Scratchpad" && summary.folderID == nil)
        #expect(try await repo.folderCounts() == FolderCounts(folders: [:], root: 1, trash: 0, scratch: 2))
        #expect(try await repo.recordPlacements(ids: [scratch[0]])[0].scratch)
        try validateLibrary()
        // Discarding needs the confirmed set and moves every live scratch record to Trash at once.
        await #expect(throws: (any Error).self) { try await repo.discardScratchpad(expecting: [scratch[0]]) }
        #expect(try await repo.records(matching: LibraryQuery(scratchpad: .only)).count == 2)
        let change = try await repo.discardScratchpad(expecting: scratch)
        #expect(change.name == "Discard Scratchpad" && change.after.allSatisfy { $0.trashed && $0.scratch })
        #expect(try await repo.records(matching: LibraryQuery(scratchpad: .only)).isEmpty)
        #expect(try await Set(repo.records(trash: true).map(\.id)) == Set(scratch))
        #expect(try await repo.folderCounts() == FolderCounts(folders: [:], root: 1, trash: 2, scratch: 0))
        try validateLibrary()
        // Library undo restores them to the Scratchpad.
        try await repo.applyPlacements(change.before, expecting: change.after)
        #expect(try await Set(repo.records(matching: LibraryQuery(scratchpad: .only)).map(\.id)) == Set(scratch))
        // Promotion: a move ends membership in the same transaction; a placement change is undoable.
        try await repo.moveRecords(ids: [scratch[0]], toFolderID: folder)
        #expect(try await repo.recordPlacements(ids: [scratch[0]])[0] == RecordPlacement(id: scratch[0], name: "Scratch one", folderID: folder, trashed: false))
        let before = try await repo.recordPlacements(ids: [scratch[1]])
        var promoted = before[0]; promoted.scratch = false
        try await repo.applyPlacements([promoted], expecting: before)
        #expect(try await repo.records().count == 3)
        #expect(try await repo.folderCounts().scratch == 0)
        try await repo.applyPlacements(before, expecting: [promoted])
        #expect(try await repo.record(id: scratch[1]).summary.isScratch)
        var invalid = before[0]; invalid.folderID = folder
        await #expect(throws: (any Error).self) { try await repo.applyPlacements([invalid], expecting: before) }
        // createFolder(moving:) also promotes.
        _ = try await repo.createFolder(name: "New with selection", parentID: nil, moving: [scratch[1]])
        #expect(try await !repo.record(id: scratch[1]).summary.isScratch)
        // Pasted text and duplicates can also go to the Scratchpad.
        let pasted = try await repo.createRecords(pastedText: "ACGTAC", folderID: nil, scratch: true)[0]
        #expect(try await repo.record(id: pasted).summary.isScratch)
        try validateLibrary()
        #expect(try await repo.integrityCheck() == "ok")
    }

    // MARK: Undo, invalidation and rollback

    @Test func contentUndoIsSharedAcrossOperationsAndFailsClosed() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importFASTA(urls: [file(">Shared undo\nACGTACGT\n")], folderID: nil)[0]
        let v1 = try await repo.record(id: id).versionID
        _ = try await repo.saveAnnotation(baseline: repo.annotationSnapshot(recordID: id), featureID: nil,
                                          edit: AnnotationEdit(type: "gene", label: "Marker", locationText: "1..4"))
        _ = try await repo.setNotes(recordID: id, notes: "Second", expectedCurrentVersionID: repo.record(id: id).versionID)
        _ = try await repo.setTopology(recordID: id, to: .circular, expectedCurrentVersionID: repo.record(id: id).versionID)
        #expect(try await repo.contentUndoState(recordID: id).undo == "Set Topology")
        try await repo.undoContent(recordID: id)
        #expect(try await repo.contentUndoState(recordID: id).undo == "Edit Notes")
        try await repo.undoContent(recordID: id)
        try await repo.undoContent(recordID: id)
        let back = try await repo.record(id: id)
        #expect(back.features.isEmpty && back.notes == nil && back.topology == .unknown)
        #expect(try await repo.version(id: back.versionID).content == repo.version(id: v1).content)
        await #expect(throws: (any Error).self) { try await repo.undoContent(recordID: id) }
        try await repo.redoContent(recordID: id)
        #expect(try await repo.record(id: id).features.count == 1)
        // A new operation ends Redo.
        _ = try await repo.setNotes(recordID: id, notes: "Branch", expectedCurrentVersionID: repo.record(id: id).versionID)
        #expect(try await repo.contentUndoState(recordID: id).redo == nil)
        // External writes, Trash and restore discard the history without writing.
        let versions = try await repo.versionIDs(recordID: id).count
        let other = try Repository.legacyWriter(at: databaseURL)
        try await other.renameRecord(id: id, name: "External rename")
        await #expect(throws: (any Error).self) { try await repo.undoContent(recordID: id) }
        #expect(try await repo.versionIDs(recordID: id).count == versions + 1)
        _ = try await repo.setNotes(recordID: id, notes: "After external", expectedCurrentVersionID: repo.record(id: id).versionID)
        try await repo.setTrashed(ids: [id], trashed: true)
        try await repo.setTrashed(ids: [id], trashed: false)
        await #expect(throws: (any Error).self) { try await repo.undoContent(recordID: id) }
        _ = try await repo.setNotes(recordID: id, notes: "Before restore", expectedCurrentVersionID: repo.record(id: id).versionID)
        let backup = try await repo.backup()
        _ = try await repo.restore(from: backup)
        await #expect(throws: (any Error).self) { try await repo.undoContent(recordID: id) }
        // Trashed records refuse content operations.
        try await repo.setTrashed(ids: [id], trashed: true)
        await #expect(throws: (any Error).self) { try await repo.setNotes(recordID: id, notes: "In Trash", expectedCurrentVersionID: repo.record(id: id).versionID) }
        try validateLibrary()
    }

    @Test func failedPublishRollsBackEveryOperationAndItsUndo() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importFASTA(urls: [file(">Atomic operations\nACGTACGT\n")], folderID: nil)[0]
        _ = try await repo.setNotes(recordID: id, notes: "Committed", expectedCurrentVersionID: repo.record(id: id).versionID)
        let saved = try await repo.record(id: id)
        let versions = try await repo.versionIDs(recordID: id)
        let undo = try await repo.contentUndoState(recordID: id)
        let db = try SQLite(path: databaseURL.path)
        func counts() throws -> [Int] {
            try ["records", "imports", "record_versions", "version_operations", "record_links", "scratch_records", "record_notes"].map {
                try db.query("SELECT count(*) AS n FROM \($0)")[0].int("n")
            }
        }
        let before = try counts()
        try await repo.installVersionPublishFailure()
        await #expect(throws: (any Error).self) { try await repo.setNotes(recordID: id, notes: "Rejected", expectedCurrentVersionID: saved.versionID) }
        await #expect(throws: (any Error).self) { try await repo.setTopology(recordID: id, to: .linear, expectedCurrentVersionID: saved.versionID) }
        await #expect(throws: (any Error).self) { try await repo.undoContent(recordID: id) }
        #expect(try await repo.record(id: id).notes == "Committed")
        #expect(try await repo.record(id: id).topology == .unknown)
        #expect(try await repo.versionIDs(recordID: id) == versions)
        #expect(try await repo.contentUndoState(recordID: id).undo == undo.undo)
        try await repo.removeVersionPublishFailure()
        // Record creation fails atomically too: no record, import, link, membership or version remains.
        try await repo.installRecordCreationFailure()
        await #expect(throws: (any Error).self) { try await repo.duplicateRecord(id: id, name: "Rejected copy", folderID: nil, scratch: true) }
        await #expect(throws: (any Error).self) { try await repo.createRecords(pastedText: "ACGT", folderID: nil, scratch: true) }
        await #expect(throws: (any Error).self) { try await repo.importSequences(urls: [self.file(">x\nACGT\n")], folderID: nil, declaredTopology: .linear) }
        #expect(try counts() == before)
        try await repo.removeRecordCreationFailure()
        try await repo.undoContent(recordID: id)
        #expect(try await repo.record(id: id).notes == nil)
        #expect(try db.query("PRAGMA foreign_key_check").isEmpty)
        try validateLibrary()
        #expect(try await repo.integrityCheck() == "ok")
    }
}

extension Repository {
    func installRecordCreationFailure() throws {
        try db.execute("CREATE TEMP TRIGGER fail_record_creation BEFORE INSERT ON record_heads BEGIN SELECT RAISE(ABORT, 'Synthetic creation failure'); END")
    }
    func removeRecordCreationFailure() throws { try db.execute("DROP TRIGGER fail_record_creation") }
}

extension Sequence {
    func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var result = [T]()
        for element in self { result.append(try await transform(element)) }
        return result
    }
}
