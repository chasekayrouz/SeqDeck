import AppKit
import Foundation
import Testing
import UniformTypeIdentifiers
import SeqDeckCore
@testable import SeqDeckApp

@MainActor @Suite struct MultipleWindowsTests {
    @Test func commitsReloadTheOtherWindowWithoutMovingItsSelection() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = AppModel(library: session)
        let second = AppModel(library: session)
        await first.start()
        await second.start()
        let repository = try #require(first.repository)
        #expect(second.repository === repository)
        let id = try await importRecord(into: first, directory: directory)
        await second.libraryChangeTask?.value
        #expect(second.records.map(\.id) == [id])
        await second.open(id)
        second.selectedBases = 2..<5
        second.inspectorVisible = false
        first.inspectorVisible = true
        first.location = "root"

        await first.renameRecord(id: id, name: "Renamed")
        await second.libraryChangeTask?.value
        #expect(second.active?.summary.name == "Renamed")
        #expect(second.records.first?.name == "Renamed")
        #expect(second.selectedBases == 2..<5)
        #expect(second.location == "all" && first.location == "root")
        #expect(!second.inspectorVisible && first.inspectorVisible)
        #expect(first.undoTarget(redo: false) == second.undoTarget(redo: false))

        first.toggleFavorites([id])
        #expect(second.favorites == [id])
        await second.libraryChangeTask?.value
        #expect(second.favoriteCount == 1)

        await first.changeTrash(ids: [id], restore: false)
        await second.libraryChangeTask?.value
        #expect(second.tabs.isEmpty && second.records.isEmpty)
        #expect(second.favoriteCount == 0)
    }

    @Test func coordinatesFollowOnlyWindowsDisplayingTheSameSavedVersion() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = AppModel(library: session)
        let second = AppModel(library: session)
        await first.start()
        await second.start()
        let id = try await importRecord(into: first, directory: directory)
        await second.libraryChangeTask?.value
        first.selectedBases = 1..<4
        await second.open(id)
        #expect(second.selectedBases == 1..<4)
        second.inspectorVisible = false
        second.selectedBases = 4..<7
        #expect(first.selectedBases == 4..<7)
        first.selectedBases = nil
        #expect(second.selectedBases == nil && !second.inspectorVisible)

        let repository = try #require(first.repository)
        let feature = try AnnotationForms.newFeature(type: "misc_feature", label: "Joined", location: "join(2..3,8..9)", length: 12)
        try await repository.commitAnnotations(baseline: repository.annotationSnapshot(recordID: id), features: [feature], name: "Add joined feature")
        try await first.annotationsChanged(recordID: id, selectedID: nil)
        await second.libraryChangeTask?.value
        first.chooseFeature(feature.id)
        #expect(second.selectedFeatureID == feature.id && second.sequenceSelection?.ranges == [1..<3, 7..<9])
        #expect(!second.inspectorVisible)

        try addScratch(to: second)
        first.selectedBases = 0..<2
        #expect(second.selectedBases == nil)
        await second.open(id)
        #expect(second.selectedBases == 0..<2)

        // Hold one window at its old snapshot while opening the newer one.
        second.close(id)
        let record = try #require(first.active)
        _ = try await repository.setNotes(recordID: id, notes: "Later", expectedCurrentVersionID: record.versionID)
        await second.open(id)
        #expect(second.active?.versionID != record.versionID && second.selectedBases == nil)
        second.selectedBases = 6..<8
        #expect(first.selectedBases == 0..<2)
    }

    @Test func duplicateDraftRequestKeepsOneDraftAndCrossWindowContentMakesItStale() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = AppModel(library: session)
        let second = AppModel(library: session)
        await first.start()
        await second.start()
        let id = try await importRecord(into: first, directory: directory)
        await second.libraryChangeTask?.value
        await second.open(id)
        let original = try #require(second.active)
        let repository = try #require(first.repository)

        second.beginDNAEditing()
        let draft = try #require(second.dnaDraft)
        #expect(draft.edit { try $0.insert(Array("GG".utf8)) })
        first.beginDNAEditing()
        #expect(first.dnaDraft == nil && second.dnaDraft === draft)
        await first.changeTrash(ids: [id], restore: false)
        #expect(try await repository.record(id: id).summary.deletedAt == nil)

        // Change the durable sequence through the real reviewed topology operation in the other window.
        first.promptSetTopology()
        try await eventually { first.topologyChange != nil }
        let change = try #require(first.topologyChange)
        change.target = .circular
        try await eventually { change.canCommit }
        await first.commitTopologyChange(change)
        await second.libraryChangeTask?.value
        #expect(second.active?.versionID != original.versionID)
        #expect(second.active?.topology == .circular)
        #expect(second.dnaDraft === draft && draft.hasChanges)
        #expect(draft.notice?.contains("another window") == true)
        second.reviewDNADraft()
        try await eventually { second.error?.contains("Your draft is kept") == true }
        #expect(second.dnaReview == nil && second.dnaDraft === draft)
        #expect(try await repository.record(id: id).bases == original.bases)
    }

    @Test func sharedUndoRejectsACommandFromAnOldHead() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = AppModel(library: session)
        let second = AppModel(library: session)
        await first.start()
        await second.start()
        let id = try await importRecord(into: first, directory: directory)
        await second.libraryChangeTask?.value
        await second.open(id)
        let repository = try #require(first.repository)
        let firstVersion = try #require(first.active?.versionID)
        _ = try await first.saveNotes(recordID: id, notes: "First", basedOn: firstVersion)
        let nextVersion = try #require(first.active?.versionID)
        _ = try await first.saveNotes(recordID: id, notes: "Second", basedOn: nextVersion)
        await second.libraryChangeTask?.value
        let shown = try #require(second.active?.versionID)
        #expect(second.undoTarget(redo: false) == .annotation)
        await first.undoAnnotation()
        await #expect(throws: (any Error).self) {
            try await repository.undoAnnotation(recordID: id, expectedCurrentVersionID: shown)
        }
        #expect(try await repository.record(id: id).notes == "First")
    }

    @Test func workspaceListLoadsLegacyAndRetainsPendingWindows() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let seed = AppModel(library: session)
        await seed.start()
        let id = try await importRecord(into: seed, directory: directory)
        session.unregister(seed)
        let legacy = WorkspaceState(location: "root", tabIDs: [id], activeID: id, inspectorVisible: false)
        try legacy.save(to: session.workspaceURL)
        #expect(WorkspaceList.load(from: session.workspaceURL).windows == [legacy])
        let other = WorkspaceState(location: "favorites", tabIDs: [id], activeID: id)
        try WorkspaceList(windows: [legacy, other]).save(to: session.workspaceURL)

        let windows = RepositoryWindows(library: session)
        await windows.primary.start()
        #expect(windows.primary.workspaceState == legacy)
        #expect(WorkspaceList.load(from: session.workspaceURL).windows == [legacy, other])
        var restored: [UUID] = []
        windows.restoreRemaining { restored.append($0) }
        windows.restoreRemaining { restored.append($0) }
        let otherID = try #require(restored.first)
        #expect(restored.count == 1)
        let second = try #require(windows.model(for: otherID))
        await second.start()
        try addScratch(to: second)
        try windows.saveWorkspaces()
        let stored = WorkspaceList.load(from: session.workspaceURL)
        #expect(stored.windows[1].tabIDs == [id] && stored.windows[1].activeID == nil)
        windows.didClose(otherID)
        #expect(WorkspaceList.load(from: session.workspaceURL).windows == [legacy])
        try Data("{\"version\":999,\"windows\":[]}".utf8).write(to: session.workspaceURL)
        #expect(WorkspaceList.load(from: session.workspaceURL) == WorkspaceList())
    }

    @Test func reopeningPrimaryKeepsTheOtherWorkspaceAndUsesANewModel() async throws {
        let (library, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let windows = RepositoryWindows(library: library)
        let original = windows.presentPrimaryWorkspace()
        await original.start()
        let id = try await importRecord(into: original, directory: directory)
        let otherID = windows.prepareWindow(recordID: id)
        let other = try #require(windows.model(for: otherID))
        await other.start()
        windows.didClose(RepositoryWindows.primaryID)
        #expect(library.workspaces.count == 1 && other.activeID == id)
        let reopened = windows.presentPrimaryWorkspace()
        await reopened.start()
        #expect(reopened !== original && reopened === windows.presentPrimaryWorkspace())
        #expect(reopened.workspaceReady && reopened.tabs.isEmpty && library.workspaces.count == 2)
        #expect(windows.model(for: otherID) === other && other.activeID == id)
    }

    @Test func focusAndQuitChecksUseAllRegisteredWindows() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let windows = RepositoryWindows(library: session)
        let first = windows.primary
        let secondID = windows.prepareWindow()
        let second = try #require(windows.model(for: secondID))
        await first.start()
        await second.start()
        _ = NSApplication.shared
        // Unordered windows have identities but never become visible or activate the app.
        let nativeFirst = NSWindow()
        let nativeSecond = NSWindow()
        let unrelated = NSWindow()
        first.nativeWindow = nativeFirst
        second.nativeWindow = nativeSecond
        #expect(windows.commandModel(for: nativeFirst) === first)
        #expect(windows.commandModel(for: nativeSecond) === second)
        #expect(windows.commandModel(for: unrelated) == nil && windows.commandModel(for: nil) == nil)

        let id = try await importRecord(into: first, directory: directory)
        await second.libraryChangeTask?.value
        await second.open(id)
        second.beginDNAEditing()
        let draft = try #require(second.dnaDraft)
        #expect(draft.edit { try $0.insert(Array("CC".utf8)) })
        try addScratch(to: first)
        second.busy = true
        let issues = WindowLifecycleIssues([first, second])
        #expect(issues.drafts == 1 && issues.scratchTabs == 1 && issues.working)
        #expect(issues.firstUnsaved === second)
        #expect(windows.terminationReply() == .terminateCancel)
        #expect(!windows.shouldClose(secondID))
        second.busy = false
        #expect(windows.terminationReply() == .terminateCancel)
        #expect(first.scratchTabs.count == 1 && second.dnaDraft === draft)
    }

    @Test func aNoteConflictKeepsTheWindowDraftAndBlocksTrash() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = AppModel(library: session)
        let second = AppModel(library: session)
        await first.start()
        await second.start()
        let id = try await importRecord(into: first, directory: directory)
        await second.libraryChangeTask?.value
        await second.open(id)
        let before = try #require(second.active)
        let draft = RecordNotesDraft(record: before)
        draft.text = "Unsaved notes in the other window"
        second.recordNotesDrafts[id] = draft
        _ = try await first.saveNotes(recordID: id, notes: "New saved notes", basedOn: before.versionID)
        await second.libraryChangeTask?.value
        #expect(second.active?.notes == "New saved notes")
        #expect(draft.conflictingNotes && draft.text == "Unsaved notes in the other window")
        #expect(WindowLifecycleIssues([first, second]).notes == 1)
        await first.changeTrash(ids: [id], restore: false)
        #expect(first.error?.contains("unsaved notes") == true)
        second.close(id)
        #expect(second.activeID == id && second.recordNotesDrafts[id] === draft)
    }

    @Test func fullRestoreReloadsAllWindowsAndRefusesToReplaceAnOpenDraft() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = AppModel(library: session)
        let second = AppModel(library: session)
        await first.start()
        await second.start()
        let id = try await importRecord(into: first, directory: directory)
        await second.libraryChangeTask?.value
        await second.open(id)
        let backup = try #require(await first.backUp())
        await first.renameRecord(id: id, name: "After backup")
        await second.libraryChangeTask?.value

        second.beginDNAEditing()
        let draft = try #require(second.dnaDraft)
        #expect(draft.edit { try $0.insert(Array("CC".utf8)) })
        await first.restoreBackup(from: backup)
        #expect(first.error?.contains("every SeqDeck window") == true)
        #expect(second.dnaDraft === draft && second.active?.summary.name == "After backup")
        second.endDNAEditing()
        try addScratch(to: second)
        second.inspectorVisible = false
        await first.restoreBackup(from: backup)
        #expect(first.active?.summary.name == "Seed")
        #expect(second.tabs.first(where: { $0.id == id })?.summary.name == "Seed")
        #expect(second.scratchTabs.count == 1 && !second.inspectorVisible)
        #expect(first.undoTarget(redo: false) == nil)
    }

    /// A full restore resets every window's notes drafts, so notes are read-only in every window
    /// while it runs, and it refuses to start over an unsaved note: typed notes are never discarded.
    @Test func notesAreReadOnlyDuringAFullRestoreWhichRefusesAnUnsavedNote() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = AppModel(library: session)
        let second = AppModel(library: session)
        await first.start()
        await second.start()
        let id = try await importRecord(into: first, directory: directory)
        await second.libraryChangeTask?.value
        await second.open(id)
        let record = try #require(second.active)
        let backup = try #require(await first.backUp())
        // The inspector's clean draft, as the notes editor holds it before any typing.
        let draft = RecordNotesDraft(record: record)

        let restore = Task { await first.restoreBackup(from: backup) }
        for _ in 0..<100 where !session.restoring { await Task.yield() }
        // Locked before the restore's first suspension, so no keystroke can start a draft it would reset.
        try #require(session.restoring)
        #expect(first.notesLocked && second.notesLocked)
        #expect(!second.editNotes(draft, recordID: id, text: "Typed during the restore"))
        #expect(!first.editNotes(RecordNotesDraft(record: record), recordID: id, text: "Typed in the restoring window"))
        #expect(draft.text == (record.notes ?? "") && !draft.dirty)
        #expect(first.recordNotesDrafts.isEmpty && second.recordNotesDrafts.isEmpty)
        // Edit DNA, the other in-place draft the reset would end, cannot start either.
        second.beginDNAEditing()
        #expect(second.dnaDraft == nil)
        await restore.value
        #expect(first.error == nil && !session.restoring && !second.notesLocked)

        #expect(second.editNotes(draft, recordID: id, text: "Typed after the restore"))
        #expect(draft.dirty && second.recordNotesDrafts[id] === draft)
        await first.restoreBackup(from: backup)
        #expect(first.error?.contains("drafts and notes") == true)
        #expect(second.recordNotesDrafts[id] === draft && draft.text == "Typed after the restore")
    }

    /// A full restore's reset, like an approved quit, closes every window's sheets, so none that
    /// takes typing opens while either runs. Ordinary busy work leaves scratch tabs editable.
    @Test func sheetsThatTakeTypingStayClosedDuringAFullRestoreOrApprovedQuit() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = AppModel(library: session)
        let second = AppModel(library: session)
        await first.start()
        await second.start()
        let created = try await first.createPastedRecords(">Circle\nACGTACGTACGT\n", name: nil, topology: .circular, destination: .folder(nil))
        let circle = try #require(created.first)
        await second.libraryChangeTask?.value
        await first.open(circle)
        #expect(first.active?.topology == .circular && first.setOriginBlocker == nil)
        try addScratch(to: second)
        let pastedID = try #require(second.activeID)
        let file = directory.appendingPathComponent("scratch.fasta")
        try Data(">From file\nGGCCGGCC\n".utf8).write(to: file)
        await second.openScratchFiles([file])
        let fileID = try #require(second.activeID)
        #expect(fileID != pastedID && second.scratchTabs[fileID]?.content.pastedText == nil)
        let backup = try #require(await first.backUp())

        // A request published anyway is cleared, so it cannot block (and mask) the next check.
        func expectSheetsStayClosed(_ phase: Comment) {
            #expect(first.setOriginBlocker == "SeqDeck is busy.", phase)
            first.promptSetOrigin()
            #expect(first.message == "Set Origin is unavailable: SeqDeck is busy." && first.dnaReview == nil, phase)
            first.dnaReview = nil
            first.showPasteNewSequence(into: .scratchTab)
            #expect(first.pasteSequence == nil, phase)
            first.pasteSequence = nil
            second.showEditScratchTab(pastedID)
            #expect(second.pasteSequence == nil, phase)
            second.pasteSequence = nil
            second.showEditScratchTab(fileID)
            #expect(second.scratchDetails == nil, phase)
            second.scratchDetails = nil
        }

        let restore = Task { await first.restoreBackup(from: backup) }
        for _ in 0..<100 where !session.restoring { await Task.yield() }
        try #require(session.restoring)
        expectSheetsStayClosed("during a full restore")
        await restore.value
        #expect(first.error == nil && !session.restoring && first.dnaReview == nil)

        second.showEditScratchTab(pastedID)
        #expect(second.pasteSequence?.scratchTabID == pastedID)
        second.pasteSequence = nil
        second.showEditScratchTab(fileID)
        #expect(second.scratchDetails?.recordID == fileID)
        second.scratchDetails = nil
        first.busy = true
        second.busy = true
        first.showPasteNewSequence(into: .scratchTab)
        #expect(first.pasteSequence?.destination == .scratchTab)
        first.pasteSequence = nil
        second.showEditScratchTab(pastedID)
        #expect(second.pasteSequence?.scratchTabID == pastedID)
        second.pasteSequence = nil
        first.busy = false
        second.busy = false

        session.terminating = true
        expectSheetsStayClosed("once Quit is approved")
        // Cancelling Quit opens them again.
        session.terminating = false
        #expect(first.setOriginBlocker == nil)
        second.showEditScratchTab(fileID)
        #expect(second.scratchDetails?.recordID == fileID)
    }

    /// The annotation editor reads its baseline before it opens. A full restore that starts during
    /// that read keeps it closed: the restore's reset would discard what is typed in it.
    @Test func anAnnotationEditorRequestedJustBeforeAFullRestoreStaysClosed() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(library: session)
        await model.start()
        _ = try await importRecord(into: model, directory: directory)
        try model.goTo("2-4")
        #expect(model.annotationRegion != nil)

        let request = model.editAnnotation(create: true)
        session.restoring = true
        await request?.value
        #expect(request != nil && model.annotationEditor == nil && model.error == nil)
        session.restoring = false
        await model.editAnnotation(create: true)?.value
        #expect(model.annotationEditor != nil)
    }

    /// A sheet that takes typing is requested before SwiftUI attaches it. A full restore started in
    /// another window meanwhile refuses rather than resetting the sheet once it opens, and quit and
    /// close count the request as an open sheet.
    @Test func aFullRestoreRefusesOverATypingSheetNotYetAttached() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = AppModel(library: session)
        let second = AppModel(library: session)
        await first.start()
        await second.start()
        let id = try await importRecord(into: first, directory: directory)
        await second.libraryChangeTask?.value
        try addScratch(to: second)
        let scratchID = try #require(second.activeID)
        let backup = try #require(await first.backUp())
        try first.goTo("2-4")

        second.showEditScratchTab(scratchID)
        await first.editAnnotation(create: true)?.value
        let pasted = try #require(second.pasteSequence), editor = try #require(first.annotationEditor)
        #expect(second.nativeWindow?.attachedSheet == nil && first.nativeWindow?.attachedSheet == nil)
        #expect(WindowLifecycleIssues([first, second]).firstSheet === first && WindowLifecycleIssues([second]).hasSheet)
        await first.restoreBackup(from: backup)
        #expect(first.error?.contains("close open sheets") == true && !session.restoring)
        #expect(second.pasteSequence?.id == pasted.id && first.annotationEditor?.id == editor.id)

        first.annotationEditor = nil
        first.error = nil
        await first.restoreBackup(from: backup)
        #expect(first.error?.contains("close open sheets") == true && second.pasteSequence?.id == pasted.id)
        second.pasteSequence = nil
        first.error = nil

        // Each other sheet that takes typing counts the same way, alone.
        let requests: [(String, () -> Void, () -> Void)] = [
            ("Duplicate", { second.promptDuplicate(id) }, { second.duplicateRequest = nil }),
            ("Bulk Rename", { second.promptBulkRename([id]) }, { second.bulkRename = nil }),
            ("Go To", { second.goToVisible = true }, { second.goToVisible = false }),
            ("Quick Open", { second.quickOpenVisible = true }, { second.quickOpenVisible = false }),
        ]
        for (name, open, close) in requests {
            open()
            #expect(second.typingSheetRequested && WindowLifecycleIssues([second]).hasSheet, "\(name)")
            await first.restoreBackup(from: backup)
            #expect(first.error?.contains("close open sheets") == true && !session.restoring, "\(name)")
            first.error = nil
            close()
        }
        #expect(!first.typingSheetRequested && !second.typingSheetRequested)
        await first.restoreBackup(from: backup)
        #expect(first.error == nil && !session.restoring && first.message.hasPrefix("Restored repository"))
    }

    /// A full restore's reset cancels import previews and empties queued opens, so it refuses
    /// while any window has import work, and the Finder open survives to be imported.
    @Test func fullRestoreRefusesWhileAnotherWindowHasPendingImportWork() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = AppModel(library: session)
        let second = AppModel(library: session)
        await first.start()
        await second.start()
        _ = try await importRecord(into: first, directory: directory)
        await second.libraryChangeTask?.value
        let backup = try #require(await first.backUp())
        let opened = directory.appendingPathComponent("opened.fasta")
        try Data(">Opened\nGGCCAATTGGCC\n".utf8).write(to: opened)
        let repository = try #require(first.repository)
        func refused(_ state: String) async {
            first.error = nil
            await first.restoreBackup(from: backup)
            #expect(first.error?.contains("Finish or cancel the import") == true, "\(state)")
            #expect(!session.restoring, "\(state)")
        }

        // A Finder open still being previewed: pending, not busy, no sheet yet.
        second.openExternal([opened])
        let review = try #require(second.importReviewPending)
        #expect(!second.busy && second.importReview == nil)
        await refused("import preview before its sheet")
        #expect(second.importReviewPending === review)
        try await eventually { second.importReviewPending == nil && !second.busy }
        #expect(try await repository.records().map(\.name).sorted() == ["Opened", "Seed"])

        second.pendingImports = [PendingImport(urls: [opened], destination: nil)]
        await refused("queued open")
        #expect(second.pendingImports.count == 1)
        second.pendingImports = []
        second.importReview = ImportReview(urls: [opened], destination: nil, destinationName: "Repository root")
        await refused("import review sheet")
        second.importReview = nil
        second.bundleImport = BundleImportSession(url: directory.appendingPathComponent("shared.seqdeck"), folderID: nil, scratch: false)
        await refused("bundle import preview")
        second.bundleImport = nil

        first.error = nil
        await first.restoreBackup(from: backup)
        #expect(first.error == nil)
        #expect(try await repository.records().map(\.name) == ["Seed"])
    }

    /// A Finder drop is accepted before its item providers deliver URLs. A full restore refuses
    /// until they reach the import queue (or fail), so its reset cannot clear the dropped file.
    @Test func fullRestoreRefusesWhileADroppedFileIsLoading() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = AppModel(library: session)
        let second = AppModel(library: session)
        await first.start()
        await second.start()
        _ = try await importRecord(into: first, directory: directory)
        await second.libraryChangeTask?.value
        let backup = try #require(await first.backUp())
        let dropped = directory.appendingPathComponent("dropped.fasta")
        try Data(">Dropped\nGGCCAATTGGCC\n".utf8).write(to: dropped)
        let repository = try #require(first.repository)

        let held = HeldFileURL()
        defer { held.release() }
        #expect(second.handleDrop([held.provider], on: .currentLocation, modifiers: []))
        #expect(session.dropsLoading == 1)
        try await held.waitUntilRequested()
        await first.restoreBackup(from: backup)
        #expect(first.error?.contains("Finish or cancel the import") == true && !session.restoring)
        #expect(session.dropsLoading == 1 && second.pendingImports.isEmpty && second.importReviewPending == nil)
        held.deliver(dropped as NSURL)
        try await eventually { session.dropsLoading == 0 && second.importReviewPending == nil && !second.busy }
        #expect(try await repository.records().map(\.name).sorted() == ["Dropped", "Seed"])

        // A provider that fails releases the restore too.
        let failing = HeldFileURL()
        defer { failing.release() }
        #expect(second.handleDrop([failing.provider], on: .currentLocation, modifiers: []))
        try await failing.waitUntilRequested()
        failing.deliver(nil, error: CocoaError(.fileReadUnknown))
        try await eventually { session.dropsLoading == 0 }
        first.error = nil
        await first.restoreBackup(from: backup)
        #expect(first.error == nil)
        #expect(try await repository.records().map(\.name) == ["Seed"])
    }

    /// Until an accepted drop's URLs reach the receiving window's import queue, that window cannot
    /// close and Quit reports unfinished work, so the file never arrives in a closed window.
    @Test func closeAndQuitWaitForADroppedFileStillLoading() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let windows = RepositoryWindows(library: session)
        let first = windows.primary
        let secondID = windows.prepareWindow()
        let second = try #require(windows.model(for: secondID))
        await first.start()
        await second.start()
        _ = try await importRecord(into: first, directory: directory)
        await second.libraryChangeTask?.value
        let dropped = directory.appendingPathComponent("dropped.fasta")
        try Data(">Dropped\nGGCCAATTGGCC\n".utf8).write(to: dropped)
        let repository = try #require(first.repository)
        #expect(!second.hasUnfinishedLibraryWork && windows.terminationReply() == .terminateNow)

        let held = HeldFileURL()
        defer { held.release() }
        #expect(second.handleDrop([held.provider], on: .currentLocation, modifiers: []))
        try await held.waitUntilRequested()
        #expect(second.dropsLoading == 1 && session.dropsLoading == 1 && first.dropsLoading == 0)
        #expect(second.hasUnfinishedLibraryWork && !WindowLifecycleIssues([first]).working)
        #expect(windows.terminationReply() == .terminateCancel && !session.terminating)
        #expect(!windows.shouldClose(secondID) && second.windowIsOpen)
        #expect(second.message == "Finish or cancel the work in this window before closing it.")
        #expect(second.pendingImports.isEmpty && second.importReviewPending == nil)

        held.deliver(dropped as NSURL)
        try await eventually { second.dropsLoading == 0 && session.dropsLoading == 0 && second.importReviewPending == nil && !second.busy }
        #expect(try await repository.records().map(\.name).sorted() == ["Dropped", "Seed"])
        #expect(windows.shouldClose(secondID))
        windows.didClose(secondID)
        #expect(windows.terminationReply() == .terminateNow)
    }

    /// Exports only read the library, but a full restore replaces it and an approved quit ends the
    /// app, so every export writer refuses then, and while its own window is busy: nothing is
    /// written and an alert says why. Uses only APIs that predate `exportBlocker`.
    @Test func exportWritersRefuseWithAReasonDuringARestoreQuitOrBusyWork() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let exports = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckExports-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exports) }
        func destination(_ ext: String) -> URL { exports.appendingPathComponent(UUID().uuidString + "." + ext) }
        let first = AppModel(library: session)
        let second = AppModel(library: session)
        await first.start()
        await second.start()
        let id = try await importRecord(into: first, directory: directory)
        await second.libraryChangeTask?.value
        await second.open(id)
        let record = try #require(second.active)
        let region = try #require(SequenceRegion(start: 2, count: 6, length: record.summary.length, circular: false))
        let selection = SelectionExportOptions(record: record, region: region, clipped: Result { try RegionExport.clip(record, region: region) })
        let canvas = GelExportCanvas(figure: try #require(try ImageExportRenderTests.gelFigure(samples: 1)), size: CGSize(width: 900, height: 460))
        let target = ImageExportTarget(view: .gel, name: "Gel", recordName: "Seed", recordLength: record.summary.length, source: .canvas(canvas))
        let image = ImageExportOptions()
        second.promptBundleExport()
        let bundle = try #require(second.bundleExport)
        await bundle.task?.value

        func expectRefusals(_ reason: String, _ state: String) async {
            let busy = second.busy
            second.error = nil
            func refused(_ action: String, _ url: URL) {
                #expect(second.error == "\(action) is unavailable: \(reason) Nothing was exported.", "\(action), \(state)")
                #expect(!FileManager.default.fileExists(atPath: url.path), "\(action), \(state)")
                second.error = nil
            }
            var url = destination("fasta")
            await second.exportFASTA([id], to: url)
            refused("Export FASTA", url)
            url = destination("gb")
            await second.exportGenBank([id], to: url)
            refused("Export GenBank", url)
            url = destination("fasta")
            await second.exportOriginal(id, to: url)
            refused("Export Original Source", url)
            // No IDs: past the check it fails before writing, so Finder never opens.
            url = destination("originals")
            await second.exportOriginalSources([], to: url)
            refused("Export Original Sources", url)
            url = destination("gb")
            await second.exportSelection(selection, to: url)
            refused("Export Selection", url)
            #expect(second.selectionExports == 0, "Export Selection, \(state)")
            url = destination("pdf")
            second.runImageExport(target, options: image, plan: target.plan(image, selectionAvailable: false), to: url)
            #expect(second.imageExportTask == nil, "Export Image, \(state)")
            await second.imageExportTask?.value
            refused("Export Image", url)
            // The bundle sheet shows the reason under "The bundle was not saved."
            url = destination("seqdeck")
            await second.exportBundle(bundle, to: url)
            var refusal: String?
            if case .failed(let message) = bundle.phase { refusal = message }
            #expect(refusal == "Export as SeqDeck Bundle is unavailable: \(reason)", "\(state)")
            #expect(!FileManager.default.fileExists(atPath: url.path), "\(state)")
            #expect(second.busy == busy, "\(state)")
        }

        session.restoring = true
        await expectRefusals("the library is being restored.", "during a full restore")
        session.restoring = false
        // An approved quit runs its backup first; the app is still quitting after it.
        session.terminating = true
        session.quitBackupRunning = true
        await expectRefusals("SeqDeck is backing up before quitting.", "during the quit backup")
        session.quitBackupRunning = false
        await expectRefusals("SeqDeck is quitting.", "once Quit is approved")
        session.terminating = false
        second.busy = true
        await expectRefusals("SeqDeck is busy.", "while the window is busy")
        second.busy = false

        // Another window's busy work does not hold these exports back.
        first.busy = true
        let fasta = destination("fasta"), genbank = destination("gb")
        await second.exportFASTA([id], to: fasta)
        await second.exportGenBank([id], to: genbank)
        first.busy = false
        let original = destination("fasta"), clipped = destination("gb"), picture = destination("pdf"), shared = destination("seqdeck")
        await second.exportOriginal(id, to: original)
        await second.exportSelection(selection, to: clipped)
        second.runImageExport(target, options: image, plan: target.plan(image, selectionAvailable: false), to: picture)
        let imageTask = try #require(second.imageExportTask)
        await imageTask.value
        await second.exportBundle(bundle, to: shared)
        #expect(second.error == nil && !second.busy)
        #expect(try Data(contentsOf: fasta) == Data(">Seed\nACGTACGTACGT\n".utf8))
        #expect(String(decoding: try Data(contentsOf: genbank), as: UTF8.self).hasPrefix("LOCUS"))
        #expect(try Data(contentsOf: original) == Data(">Seed\nACGTACGTACGT\n".utf8))
        #expect(try Data(contentsOf: clipped) == (try selection.clipped.get().genbank()))
        #expect(try Data(contentsOf: picture).starts(with: Data("%PDF".utf8)))
        var saved = false
        if case .finished = bundle.phase { saved = true }
        #expect(saved && FileManager.default.fileExists(atPath: shared.path))
        second.endBundleExport(bundle)
    }

    /// Export commands share one reason they are unavailable: their menus disable on it, and a
    /// command started anyway (from a canvas menu) says why. Another window's busy work does not
    /// count. Commands are started only where they cannot open a Save panel in tests.
    @Test func exportCommandsSayWhyTheyAreUnavailableDuringARestoreQuitOrBusyWork() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = AppModel(library: session)
        let second = AppModel(library: session)
        await first.start()
        await second.start()
        let id = try await importRecord(into: first, directory: directory)
        await second.libraryChangeTask?.value
        await second.open(id)
        second.selectedBases = 2..<8
        #expect(second.exportBlocker == nil && second.canExportImage && second.canExportBundle())

        // No canvas is on screen and no window holds a Save panel, so these never open one.
        func expectRefusals(_ reason: String, _ state: String, also commands: [(String, () -> Void)] = []) {
            #expect(second.exportBlocker == reason && !second.canExportImage && !second.canExportBundle(), "\(state)")
            let panelFree: [(String, () -> Void)] = [
                ("Export Image", { second.promptImageExport(.map) }),
                ("Copy Image", { second.copyImage(.map) }),
                ("Export Selection", { second.promptSelectionExport() }),
            ]
            for (action, command) in panelFree + commands {
                second.error = nil
                let pasteboard = NSPasteboard.general.changeCount
                command()
                #expect(second.error == "\(action) is unavailable: \(reason)", "\(action), \(state)")
                #expect(second.imageExportTask == nil && NSPasteboard.general.changeCount == pasteboard, "\(action), \(state)")
            }
            second.error = nil
        }

        // Held directly, like the writer test; the release-bundle check clicks during a real restore.
        session.restoring = true
        #expect(first.exportBlocker == "the library is being restored.")
        expectRefusals("the library is being restored.", "during a full restore")
        session.restoring = false
        #expect(second.exportBlocker == nil)

        session.terminating = true
        session.quitBackupRunning = true
        expectRefusals("SeqDeck is backing up before quitting.", "during the quit backup",
                       also: [("Export Sequences", { second.promptSequencesExport([id]) })])
        session.quitBackupRunning = false
        expectRefusals("SeqDeck is quitting.", "once Quit is approved")
        session.terminating = false

        second.busy = true
        expectRefusals("SeqDeck is busy.", "while the window is busy", also: [
            ("Export GenBank", { second.promptGenBankExport(id) }),
            ("Export Original Source", { second.promptOriginalExport(id) }),
            ("Export FASTA", { second.promptFASTAExport([id]) }),
            ("Export Sequences", { second.promptSequencesExport([id]) }),
        ])
        second.busy = false
        first.busy = true
        #expect(first.exportBlocker == "SeqDeck is busy." && !first.canExportBundle())
        #expect(second.exportBlocker == nil && second.canExportImage && second.canExportBundle())
        first.busy = false
    }

    /// Closing a window unregisters its model, so restore and quit no longer see its work. An export
    /// whose window closed while it read the library (before its Save panel) never writes.
    @Test func aClosedWindowsExportWritersWriteNothing() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let exports = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckExports-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exports) }
        let first = AppModel(library: session)
        let second = AppModel(library: session)
        await first.start()
        await second.start()
        let id = try await importRecord(into: first, directory: directory)
        await second.libraryChangeTask?.value
        await second.open(id)
        let record = try #require(second.active)
        let region = try #require(SequenceRegion(start: 2, count: 6, length: record.summary.length, circular: false))
        let selection = SelectionExportOptions(record: record, region: region, clipped: Result { try RegionExport.clip(record, region: region) })
        let canvas = GelExportCanvas(figure: try #require(try ImageExportRenderTests.gelFigure(samples: 1)), size: CGSize(width: 900, height: 460))
        let target = ImageExportTarget(view: .gel, name: "Gel", recordName: "Seed", recordLength: record.summary.length, source: .canvas(canvas))
        let image = ImageExportOptions()

        // What RepositoryWindows.didClose does to the model.
        second.releaseClosedWindow()
        session.unregister(second)
        func url(_ ext: String) -> URL { exports.appendingPathComponent(UUID().uuidString + "." + ext) }
        let fasta = url("fasta"), genbank = url("gb"), original = url("fasta"), originals = url("originals"), clipped = url("gb"), picture = url("pdf")
        await second.exportFASTA([id], to: fasta)
        await second.exportGenBank([id], to: genbank)
        await second.exportOriginal(id, to: original)
        // No IDs: past the check it fails with an error before writing, so Finder never opens.
        await second.exportOriginalSources([], to: originals)
        await second.exportSelection(selection, to: clipped)
        second.runImageExport(target, options: image, plan: target.plan(image, selectionAvailable: false), to: picture)
        await second.imageExportTask?.value
        #expect(second.error == nil && !second.busy && second.imageExportTask == nil)
        for written in [fasta, genbank, original, originals, clipped, picture] {
            #expect(!FileManager.default.fileExists(atPath: written.path), "\(written.lastPathComponent)")
        }
        // The open window still exports.
        await first.exportFASTA([id], to: fasta)
        #expect(first.error == nil && FileManager.default.fileExists(atPath: fasta.path))
    }

    /// An Export Selection that is writing is unfinished work, so a full restore started in another
    /// window refuses until the file is published.
    @Test func aFullRestoreRefusesWhileAnotherWindowWritesASelectionExport() async throws {
        let (session, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let exports = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckExports-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exports) }
        let first = AppModel(library: session)
        let second = AppModel(library: session)
        await first.start()
        await second.start()
        let id = try await importRecord(into: first, directory: directory)
        await second.libraryChangeTask?.value
        await second.open(id)
        let record = try #require(second.active)
        let region = try #require(SequenceRegion(start: 2, count: 6, length: record.summary.length, circular: false))
        let options = SelectionExportOptions(record: record, region: region, clipped: Result { try RegionExport.clip(record, region: region) })
        let backup = try #require(await first.backUp())
        let url = exports.appendingPathComponent("selection.gb")

        let writer = Phase4IntegrationTests.HeldWriter()
        defer { writer.abandon() }
        let export = Task { await second.exportSelection(options, to: url, write: writer.write) }
        try await writer.waitUntilStarted()
        await first.restoreBackup(from: backup)
        #expect(first.error?.contains("every SeqDeck window") == true && !session.restoring)
        writer.release.yield()
        await export.value
        #expect(second.error == nil)
        #expect(try Data(contentsOf: url) == (try options.clipped.get().genbank()))
        first.error = nil
        await first.restoreBackup(from: backup)
        #expect(first.error == nil && first.message.hasPrefix("Restored repository"))
    }

    /// A dropped file's URL that is delivered only when the test says so. `release()` (for
    /// teardown) fails a load that is still held, or not yet requested, so a failed test never
    /// leaves the drop's task waiting.
    final class HeldFileURL: @unchecked Sendable {
        let provider = NSItemProvider()
        private let lock = NSLock()
        private var completion: NSItemProvider.CompletionHandler?
        private var released = false
        private let requested: AsyncStream<Void>

        init() {
            let (requested, request) = AsyncStream<Void>.makeStream()
            self.requested = requested
            provider.registerItem(forTypeIdentifier: UTType.fileURL.identifier) { [lock] completion, _, _ in
                let late = lock.withLock {
                    if !self.released { self.completion = completion }
                    return self.released
                }
                if late { completion?(nil, CocoaError(.userCancelled)) }
                request.yield()
            }
        }

        func waitUntilRequested() async throws { try await nextEvent(of: requested, "The drop's request for its file URL") }
        func deliver(_ item: NSSecureCoding?, error: Error? = nil) {
            let pending = lock.withLock {
                defer { completion = nil; released = true }
                return completion
            }
            pending?(item, error)
        }
        func release() { deliver(nil, error: CocoaError(.userCancelled)) }
    }

    private func temporaryLibrary() throws -> (LibrarySession, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (LibrarySession(databaseURL: directory.appendingPathComponent("repository.sqlite")), directory)
    }

    private func importRecord(into model: AppModel, directory: URL) async throws -> String {
        let input = directory.appendingPathComponent("seed.fasta")
        try Data(">Seed\nACGTACGTACGT\n".utf8).write(to: input)
        await model.importURLs([input], destination: nil)
        return try #require(model.activeID)
    }

    private func addScratch(to model: AppModel) throws {
        let text = "ACGT"
        try model.openScratchTab(PastedText.parse(text), text: text, name: nil, topology: .unknown)
    }

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }
}
