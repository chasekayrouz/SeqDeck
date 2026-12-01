import Foundation
import AppKit
import UniformTypeIdentifiers
import Testing
@testable import SeqDeckApp
@testable import SeqDeckCore

/// Paste, duplicate, notes, Scratchpad and scratch tabs through the model, in temporary libraries.
extension Phase4IntegrationTests {
    func freshModel(in directory: URL) async throws -> AppModel {
        let model = AppModel(databaseURL: directory.appendingPathComponent("library/repository.sqlite"))
        await model.start()
        return model
    }

    var genBankFixture: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Fixtures/GenBank/circular.gb").standardized
    }

    func libraryUndoChange(_ model: AppModel, redo: Bool = false) throws -> LibraryChange {
        guard case .library(let change)? = model.undoTarget(redo: redo) else { throw TimedOut() }
        return change
    }

    @Test func pastedRecordsLandInTheirDestinationAndUndoMovesThemToTrash() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await freshModel(in: dir)
        let repository = try #require(model.repository)
        let folder = try await repository.createFolder(name: "Pasted", parentID: nil)
        await model.refresh()
        let text = ">alpha\nACGTACGT\n>beta\nGGCCGGCC\n"
        let ids = try await model.createPastedRecords(text, name: nil, topology: .circular, destination: .folder(folder))
        #expect(ids.count == 2 && model.error == nil)
        for id in ids {
            let record = try await repository.record(id: id)
            #expect(record.topology == .circular && record.summary.folderID == folder && !record.summary.isScratch)
            #expect(try await repository.originalSource(recordID: id).bytes == Data(text.utf8))
        }
        let change = try libraryUndoChange(model)
        #expect(change.name == LibraryChange.pasteTitle && model.undoMenuTitle(redo: false) == "Undo New Sequence from Paste")
        await model.applyLibraryUndo(change, redo: false)
        #expect(try await repository.records(trash: true).count == 2)
        #expect(try await repository.records().isEmpty)
        await model.applyLibraryUndo(try libraryUndoChange(model, redo: true), redo: true)
        #expect(try await repository.records().count == 2)
        // Into the Scratchpad: hidden from All Sequences, listed in the Scratchpad location.
        let scratch = try await model.createPastedRecords("acgtnn", name: "Primer scratch", topology: nil, destination: .scratchpad)
        #expect(try await repository.record(id: scratch[0]).summary.isScratch)
        #expect(model.folderCounts.scratch == 1 && model.folderCounts.total == 2)
        model.location = AppModel.scratchpadLocation
        await model.refresh()
        #expect(model.records.map(\.id) == scratch && model.locationName == "Scratchpad" && model.folderID == nil)
        #expect(model.placementPath(model.records[0]) == "Scratchpad")
        model.location = "all"
        await model.refresh()
        #expect(model.records.count == 2)
        model.search = "Primer"
        await model.refresh()
        #expect(model.records.isEmpty && model.libraryEmptyMessage.detail?.contains("listed only in the Scratchpad") == true)
        await #expect(throws: (any Error).self) { try await model.createPastedRecords("ACGU", name: nil, topology: nil, destination: .scratchpad) }
    }

    @Test func scratchTabsStayInMemoryUntilSavedAndSurviveLibraryReloads() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await populatedModel(in: dir)
        let repository = try #require(model.repository)
        let reference = try #require(model.activeID)
        let text = "acgt acgt\nGGCC 12\n"
        try model.openScratchTab(try PastedText.parse(text), text: text, name: nil, topology: .linear)
        let id = try #require(model.activeID)
        #expect(ScratchTab.isScratchID(id) && model.activeIsScratch && model.tabs.map(\.id) == [reference, id])
        #expect(model.active?.summary.name == "Scratch 1" && model.active?.topology == .linear && model.active?.bases == "ACGTACGTGGCC")
        #expect(model.annotationRegion == nil && model.boundaryEditingBlocker != nil && !model.canAnnotateFromLibrary)
        #expect(model.placementPath(try #require(model.active).summary) == "Unsaved scratch tab")
        // The workspace stays ID-only and never names the unsaved tab.
        #expect(model.workspaceState.tabIDs == [reference] && model.workspaceState.activeID == nil)
        #expect(!(try String(contentsOf: model.workspaceURL, encoding: .utf8)).contains(ScratchTab.prefix))
        #expect(try await repository.records(matching: LibraryQuery(scratchpad: .included)).count == 1)
        // Library changes reload tabs from the repository; the scratch tab keeps its place and focus.
        await model.renameRecord(id: reference, name: "Renamed reference")
        #expect(model.tabs.map(\.id) == [reference, id] && model.activeID == id && model.tabs[0].summary.name == "Renamed reference")
        model.setScratchTopology(id, .circular)
        #expect(model.active?.topology == .circular && model.scratchTabs[id]?.topology == .circular)
        // Saving stores the exact text and puts the saved record in the tab's place.
        let saved = try await model.saveScratchTab(id, to: .scratchpad)
        #expect(model.scratchTabs.isEmpty && model.tabs.map(\.id) == [reference, saved] && model.activeID == saved)
        let record = try await repository.record(id: saved)
        #expect(record.summary.isScratch && record.topology == .circular && record.summary.name == "Scratch 1")
        #expect(try await repository.originalSource(recordID: saved).bytes == Data(text.utf8))
        #expect(try libraryUndoChange(model).name == LibraryChange.pasteTitle)
        // A GenBank scratch tab keeps its LOCUS topology; one sequence per tab.
        let gb = try String(contentsOf: genBankFixture, encoding: .utf8)
        try model.openScratchTab(try PastedText.parse(gb), text: gb, name: nil, topology: .unknown)
        let plasmid = try #require(model.activeID)
        #expect(model.active?.topology == .circular && (model.active?.features.count ?? 0) > 0)
        model.setScratchTopology(plasmid, .linear)
        #expect(model.active?.topology == .circular)
        #expect(throws: (any Error).self) { try model.openScratchTab(try PastedText.parse(">a\nAC\n>b\nGT\n"), text: "", name: nil, topology: .unknown) }
        // A backup restore replaces every library tab; scratch tabs remain.
        let backup = try #require(await model.backUp())
        await model.restoreBackup(from: backup)
        #expect(model.tabs.contains { $0.id == plasmid } && model.scratchTabs[plasmid] != nil)
        #expect(model.error == nil)
    }

    @Test func updatingScratchDNAInvalidatesSavedViewState() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await freshModel(in: dir)
        let original = "ACGTACGT"
        try model.openScratchTab(PastedText.parse(original), text: original, name: nil, topology: .linear)
        let record = try #require(model.active)
        model.showComparison()
        let session = try #require(model.comparisons[record.id])
        #expect(session.changes.readOnlyReason != nil)
        let range = try #require(SequenceRegion(start: 4, count: 3, length: 8, circular: false))
        model.chooseSequence(SequenceSelection(region: range))
        let changed = "GGTT"
        try model.updateScratchTab(record.id, pasted: PastedText.parse(changed), text: changed, name: nil, topology: .linear)
        #expect(model.active?.bases == changed && model.sequenceSelection == nil)
        #expect(session.changedReference?.bases == changed)
        #expect(model.featurePasteBlocker != nil && model.featureCopyBlocker != nil)
        let repository = try #require(model.repository)
        #expect(try await repository.records(matching: LibraryQuery(scratchpad: .included)).isEmpty)
    }

    @Test func scratchFileAnnotationsAreReviewedInMemoryAndPromotedAsOneGroup() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await freshModel(in: dir)
        let repository = try #require(model.repository)
        let source = dir.appendingPathComponent("multiple.genbank")
        let bytes = try Data(contentsOf: genBankFixture.deletingLastPathComponent().appendingPathComponent("multiple.genbank"))
        try bytes.write(to: source)
        let invalid = dir.appendingPathComponent("invalid.fasta")
        try Data(">invalid\nXYZ\n".utf8).write(to: invalid)
        await model.openScratchFiles([source, invalid])
        #expect(model.error?.contains("invalid.fasta") == true)
        let opened = model.tabs
        #expect(opened.count == 2 && model.activeID == opened.first?.id)
        let first = try #require(opened.first)
        #expect(model.scratchTabs[first.id]?.content.sequence.count == 2)
        #expect(model.scratchTabs[first.id]?.content.sequence.index == 0)
        #expect(model.workspaceState.tabIDs.isEmpty && model.workspaceState.activeID == nil)
        #expect(try await repository.records(matching: LibraryQuery(scratchpad: .included)).isEmpty)
        let remote = try #require(first.features.first { $0.rawLocation.contains("J00194") })
        model.chooseFeature(remote.id)
        model.editAnnotation()
        let request = try #require(model.annotationEditor)
        let revised = try remote.edited(type: remote.type, label: "Reviewed remote", location: nil, qualifiers: remote.qualifiers, length: first.summary.length)
        let edited = first.features.map { $0.id == remote.id ? revised : $0 }
        try await model.commitEditedFeatures(request, features: edited, selecting: remote.id, name: "Edit Annotation")
        model.annotationEditor = nil
        let reviewed = try #require(model.active)
        let updated = try #require(reviewed.features.first { $0.id == remote.id })
        #expect(updated.label == "Reviewed remote" && updated.rawLocation == remote.rawLocation && updated.location == remote.location)
        #expect(updated.qualifiers == remote.qualifiers && updated.provenance.hasPrefix(remote.provenance))
        #expect(model.scratchUndoName(redo: false) == "Edit Annotation")
        model.undoScratchEdit(redo: false)
        #expect(model.active?.features == first.features)
        model.undoScratchEdit(redo: true)
        #expect(model.active?.features == reviewed.features)
        // A form opened on an earlier revision cannot overwrite changes or move to a saved record.
        await #expect(throws: (any Error).self) {
            try await model.commitEditedFeatures(request, features: first.features, selecting: nil, name: "Edit Annotation")
        }
        #expect(try await repository.records(matching: LibraryQuery(scratchpad: .included)).isEmpty)
        #expect(try Data(contentsOf: source) == bytes)
        let ids = opened.map(\.id)
        await #expect(throws: (any Error).self) {
            try await model.promoteScratchTabs(ids, to: .folder(UUID().uuidString), closing: true)
        }
        #expect(model.tabs.map(\.id) == ids && model.scratchTabs.values.allSatisfy { !$0.saving })
        #expect(try await repository.records(matching: LibraryQuery(scratchpad: .included)).isEmpty)
        // Promotion uses captured evidence even if the original path has since changed.
        let replacement = Data(">updated outside SeqDeck\nACGT\n".utf8)
        try replacement.write(to: source)
        let promoted = try await model.promoteScratchTabs(ids, to: .scratchpad, closing: true)
        #expect(promoted.count == 2 && model.tabs.isEmpty && model.scratchTabs.isEmpty)
        #expect(try Data(contentsOf: source) == replacement)
        let saved = try await repository.record(id: promoted[0])
        #expect(saved.features == reviewed.features && saved.summary.isScratch)
        #expect(saved.originalHeader == first.originalHeader && saved.metadata == first.metadata && saved.topology == .circular)
        #expect(try await repository.versionSummaries(recordID: saved.id).map(\.kind) == [.imported, .annotation])
        let importIDs = try await (repository.sequenceRecord(id: promoted[0]).importID, repository.sequenceRecord(id: promoted[1]).importID)
        #expect(importIDs.0 == importIDs.1)
        for id in promoted { #expect(try await repository.originalSource(recordID: id).bytes == bytes) }
        let undo = try libraryUndoChange(model)
        #expect(undo.after.map(\.id) == promoted)
        await model.applyLibraryUndo(undo, redo: false)
        #expect(try await repository.records(trash: true).count == 2)
        await model.applyLibraryUndo(try libraryUndoChange(model, redo: true), redo: true)
        #expect(try await repository.records(matching: LibraryQuery(scratchpad: .only)).count == 2)
    }

    @Test func optionFileDropOpensFASTARecordsAndAllowsCreatingAndDeletingAnAnnotation() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await freshModel(in: dir)
        let repository = try #require(model.repository)
        let source = dir.appendingPathComponent("option-drop.fasta")
        let bytes = Data(">one full header\r\nACGTACGT\r\n>two\r\nAACC\r\n".utf8)
        try bytes.write(to: source)
        let provider = NSItemProvider(item: source.dataRepresentation as NSData, typeIdentifier: UTType.fileURL.identifier)
        #expect(model.handleDrop([provider], on: .scratchpad, modifiers: .option))
        for _ in 0..<100 where model.tabs.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.tabs.map(\.originalHeader) == ["one full header", "two"])
        let first = try #require(model.active)
        #expect(first.topology == .unknown && model.activeIsScratch)
        model.setScratchTopology(first.id, .circular)
        try model.goTo("2-4")
        #expect(model.annotationRegion != nil)
        model.editAnnotation(create: true)
        let request = try #require(model.annotationEditor)
        let feature = try AnnotationForms.newFeature(type: "misc_feature", label: "Reviewed region", location: "2..4",
                                                     qualifiers: [], length: first.summary.length)
        try await model.commitEditedFeatures(request, features: [feature], selecting: feature.id, name: "Create Annotation")
        model.annotationEditor = nil
        model.deleteSelectedAnnotation()
        #expect(model.active?.features.isEmpty == true)
        model.undoScratchEdit(redo: false)
        #expect(model.active?.features.map(\.id) == [feature.id])
        #expect(model.dnaEditingBlocker != nil && model.boundaryEditingBlocker != nil && model.featurePasteBlocker != nil)
        let folder = try await repository.createFolder(name: "Reviewed", parentID: nil)
        let saved = try await model.saveScratchTab(first.id, name: "First reviewed", to: .folder(folder))
        let record = try await repository.record(id: saved)
        #expect(record.summary.name == "First reviewed" && record.summary.folderID == folder && record.topology == .circular)
        #expect(record.originalHeader == first.originalHeader && record.features.map(\.id) == [feature.id])
        #expect(try await repository.originalSource(recordID: saved).bytes == bytes)
        let sibling = try #require(model.tabs.last?.id)
        let later = try await model.saveScratchTab(sibling, to: .scratchpad)
        let importIDs = try await (repository.sequenceRecord(id: saved).importID, repository.sequenceRecord(id: later).importID)
        #expect(importIDs.0 == importIDs.1)
        #expect(try Data(contentsOf: source) == bytes)
    }

    @Test func discardScratchpadAndMoveToLibraryAreUndoableLibraryChanges() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await freshModel(in: dir)
        let repository = try #require(model.repository)
        let folder = try await repository.createFolder(name: "Kept", parentID: nil)
        let url = dir.appendingPathComponent("scratch.fasta")
        try Data(">one\nACGTAC\n>two\nGGTTAA\n>three\nCCAATT\n".utf8).write(to: url)
        let review = ImportReview(urls: [url], destination: nil, destinationName: "Repository root", scratch: true)
        review.load(try await repository.previewImport(urls: [url])) { _ in "Repository root" }
        model.importReviewPending = review
        await model.commitImportReview(review)
        let ids = try await repository.records(matching: LibraryQuery(scratchpad: .only)).map(\.id)
        #expect(ids.count == 3 && model.message.contains("into the Scratchpad"))
        // Move to Library: into a folder, and to the root (both end membership); Undo returns them.
        await model.moveRecords(ids: [ids[0]], folderID: folder)
        await model.moveRecords(ids: [ids[1]], folderID: nil)
        #expect(try await repository.recordPlacements(ids: [ids[0], ids[1]]).map(\.scratch) == [false, false])
        #expect(try await repository.record(id: ids[1]).summary.folderID == nil)
        await model.applyLibraryUndo(try libraryUndoChange(model), redo: false)
        #expect(try await repository.record(id: ids[1]).summary.isScratch)
        await model.applyLibraryUndo(try libraryUndoChange(model), redo: false)
        #expect(try await repository.records(matching: LibraryQuery(scratchpad: .only)).count == 3)
        // Discard: every live Scratchpad record to Trash in one step; their tabs close.
        await model.open(ids[2])
        await model.discardScratchpad(ids)
        #expect(try await repository.records(matching: LibraryQuery(scratchpad: .only)).isEmpty)
        #expect(try await repository.records(trash: true).count == 3 && model.tabs.isEmpty)
        let change = try libraryUndoChange(model)
        #expect(change.name == LibraryChange.discardScratchpadTitle)
        await model.applyLibraryUndo(change, redo: false)
        #expect(try await repository.records(matching: LibraryQuery(scratchpad: .only)).count == 3)
        // A stale confirmation discards nothing.
        await model.discardScratchpad([ids[0]])
        #expect(model.error != nil)
        #expect(try await repository.records(matching: LibraryQuery(scratchpad: .only)).count == 3)
    }

    @Test func duplicateOpensACopyThatNamesItsOriginAndUndoTrashesIt() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await populatedModel(in: dir)
        let repository = try #require(model.repository)
        let source = try #require(model.active)
        let folder = try await repository.createFolder(name: "Copies", parentID: nil)
        await model.refresh()
        #expect(model.duplicateTarget == source.id && model.canDuplicate(source.id))
        let request = DuplicateRequest(source: source.summary)
        #expect(request.original == .folder(nil))
        try await model.duplicateRecord(request, name: source.summary.name + " copy", destination: .folder(folder))
        let copy = try #require(model.active)
        #expect(copy.id != source.id && copy.summary.name == "Reference copy" && copy.summary.folderID == folder && copy.bases == source.bases)
        let history = RecordHistoryState(recordID: copy.id, repository: repository)
        await history.reload()
        await history.loadOrigin()
        let first = try #require(history.summaries.last)
        #expect(history.label(first) == "Duplicated from “Reference” version 1")
        let change = try libraryUndoChange(model)
        #expect(change.name == LibraryChange.duplicateTitle)
        await model.applyLibraryUndo(change, redo: false)
        #expect(try await repository.record(id: copy.id).summary.deletedAt != nil && !model.tabs.contains { $0.id == copy.id })
        #expect(try await repository.record(id: source.id).summary.deletedAt == nil)
        // Scratch tabs and Trash records cannot be duplicated.
        try model.openScratchTab(try PastedText.parse("ACGT"), text: "ACGT", name: nil, topology: .unknown)
        #expect(!model.canDuplicate(model.activeID))
        #expect(model.duplicateTarget == nil || model.duplicateTarget != model.activeID)
        #expect(!model.canDuplicate(copy.id))
    }

    @Test func notesSaveAsVersionsAndJoinEditUndoRecency() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await populatedModel(in: dir)
        let repository = try #require(model.repository)
        let record = try #require(model.active)
        let text = "Grown at 30 °C.\nSequence-verified 2026-11-17."
        #expect(try await model.saveNotes(recordID: record.id, notes: text, basedOn: record.versionID))
        #expect(model.active?.notes == text && model.active?.versionID != record.versionID)
        #expect(try await repository.version(id: model.active!.versionID).kind == .notes)
        #expect(model.undoTarget(redo: false) == .annotation && model.undoMenuTitle(redo: false) == "Undo Edit Notes")
        // An unchanged save writes nothing; a stale baseline refuses without writing.
        #expect(try await !model.saveNotes(recordID: record.id, notes: text, basedOn: model.active!.versionID))
        await #expect(throws: (any Error).self) { try await model.saveNotes(recordID: record.id, notes: "Stale", basedOn: record.versionID) }
        #expect(try await repository.versionIDs(recordID: record.id).count == 2)
        // All Text search finds notes.
        model.searchScope = .allText
        model.search = "Sequence-verified"
        await model.refresh()
        #expect(model.records.map(\.id) == [record.id])
        // ⌘Z appends an undo version restoring the earlier notes; a library change afterwards wins recency.
        await model.undoAnnotation()
        #expect(model.active?.notes == nil)
        await model.renameRecord(id: record.id, name: "Renamed")
        #expect(try libraryUndoChange(model).name.hasPrefix("Rename"))
    }

    @Test func dirtyNotesRebaseAcrossRenameAndRefuseNewerNotes() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await populatedModel(in: dir)
        let repository = try #require(model.repository)
        let original = try #require(model.active)
        let draft = RecordNotesDraft(record: original)
        draft.text = "Local unsaved notes"

        await model.renameRecord(id: original.id, name: "Renamed")
        let renamed = try #require(model.active)
        draft.synchronize(with: renamed)
        #expect(draft.baseVersion == renamed.versionID && !draft.conflictingNotes)

        _ = try await repository.setNotes(recordID: original.id, notes: "Saved elsewhere", expectedCurrentVersionID: renamed.versionID)
        let newer = try await repository.record(id: original.id)
        draft.synchronize(with: newer)
        draft.save(record: newer, model: model)
        #expect(draft.conflictingNotes && !draft.saving)
        #expect(draft.text == "Local unsaved notes" && draft.baseVersion == renamed.versionID)
        #expect(try await repository.record(id: original.id).notes == "Saved elsewhere")

        draft.revert(to: newer)
        #expect(!draft.dirty && !draft.conflictingNotes && draft.text == "Saved elsewhere")
    }

    @Test func importReviewDeclaresFASTATopologyAndDuplicatesFollowIt() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await freshModel(in: dir)
        let repository = try #require(model.repository)
        let existing = dir.appendingPathComponent("existing.fasta")
        try Data(">stored circular\nACGTACGTAC\n".utf8).write(to: existing)
        _ = try await repository.importSequences(urls: [existing], folderID: nil, declaredTopology: .circular)
        let url = dir.appendingPathComponent("copies.fasta")
        try Data(">copy one\nACGTACGTAC\n>copy two\nACGTACGTAC\n>other\nGGGGCCCCAA\n".utf8).write(to: url)
        let review = ImportReview(urls: [url, genBankFixture], destination: nil, destinationName: "Repository root")
        review.load(try await repository.previewImport(urls: [url, genBankFixture])) { _ in "Repository root" }
        let one = ImportItemID(file: 0, sequence: 0), two = ImportItemID(file: 0, sequence: 1), other = ImportItemID(file: 0, sequence: 2)
        let rows = Dictionary(uniqueKeysWithValues: review.groups.flatMap(\.rows).map { ($0.id, $0) })
        #expect(review.declarable.contains(one) && rows[one]?.declarable == true && rows[one]?.topology == "Unknown")
        #expect(rows[one]?.badges.first?.kind == "same DNA, different topology")
        // Unknown == Unknown: the second copy matches the first exactly.
        #expect(review.exactDuplicates.contains(two) && !review.exactDuplicates.contains(one))
        review.declare(.circular, for: [one])
        var updated = Dictionary(uniqueKeysWithValues: review.groups.flatMap(\.rows).map { ($0.id, $0) })
        #expect(updated[one]?.topology == "Circular" && updated[one]?.circular == true && updated[one]?.badges.first?.exact == true)
        #expect(review.exactDuplicates.contains(one) && !review.exactDuplicates.contains(two))
        #expect(updated[two]?.badges.contains { $0.text.contains("copy one") && !$0.exact } == true)
        review.declare(.circular, for: Array(review.declarable))
        updated = Dictionary(uniqueKeysWithValues: review.groups.flatMap(\.rows).map { ($0.id, $0) })
        #expect(review.exactDuplicates.isSuperset(of: [one, two]) && updated[other]?.topology == "Circular")
        review.declare(.unknown, for: [other])
        #expect(review.declaredTopologies[other] == nil && review.declaredTopologies[one] == .circular)
        // GenBank rows are not declarable.
        #expect(!review.declarable.contains(ImportItemID(file: 1, sequence: 0)))
        review.included = [one, other]
        review.scratch = true
        model.importReviewPending = review
        await model.commitImportReview(review)
        let imported = try await repository.records(matching: LibraryQuery(scratchpad: .only))
        #expect(imported.count == 2 && model.error == nil)
        #expect(imported.first { $0.name == "copy one" }?.topology == .circular)
        #expect(imported.first { $0.name == "other" }?.topology == .unknown)
    }
}
