import AppKit
import SwiftUI
import Testing
@testable import SeqDeckApp
@testable import SeqDeckCore

/// Model seams in isolated temporary libraries. No windows, app launch or daily preferences.
@MainActor struct Phase4IntegrationTests {
    struct TimedOut: Error {}

    func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckPhase4-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TimedOut()
    }

    func populatedModel(in directory: URL) async throws -> AppModel {
        try await populate(AppModel(databaseURL: directory.appendingPathComponent("library/repository.sqlite")), in: directory)
    }

    /// For quit checks: `AppDelegate` replies to AppKit through `RepositoryWindows.terminationReply`.
    func populatedWindows(in directory: URL) async throws -> RepositoryWindows {
        let windows = RepositoryWindows(library: LibrarySession(databaseURL: directory.appendingPathComponent("library/repository.sqlite")))
        _ = try await populate(windows.primary, in: directory)
        return windows
    }

    private func populate(_ model: AppModel, in directory: URL) async throws -> AppModel {
        await model.start()
        let url = directory.appendingPathComponent("reference.fasta")
        try Data((">Reference\n" + ImageExportRenderTests.randomDNA(900, seed: 11) + "\n").utf8).write(to: url)
        await model.importURLs([url], destination: nil)
        #expect(model.error == nil)
        return model
    }

    @Test func finderImportsWaitForSheetsAndRetainEachDestination() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = AppModel(databaseURL: dir.appendingPathComponent("library/repository.sqlite"))
        await model.start()
        let repository = try #require(model.repository)
        let folder = try await repository.createFolder(name: "Destination", parentID: nil)
        await model.refresh()
        let first = dir.appendingPathComponent("one.fasta"), second = dir.appendingPathComponent("two.fasta")
        try Data(">One\nACGTTGCA\n".utf8).write(to: first)
        try Data(">Two\nGGTTCCAA\n".utf8).write(to: second)
        model.quickOpenVisible = true
        model.reviewImport([first], destination: folder)
        model.reviewImport([second], destination: nil)
        #expect(model.importReviewPending == nil && model.pendingImports.count == 2)
        #expect(try await repository.records().isEmpty)
        model.location = "favorites"
        model.quickOpenVisible = false
        model.flushPendingOpens()
        try await eventually { !model.busy && model.importReviewPending == nil && model.pendingImports.isEmpty }
        let records = try await repository.records()
        #expect(records.count == 2)
        #expect(records.first { $0.name == "One" }?.folderID == folder)
        #expect(records.first { $0.name == "Two" }?.folderID == nil)
        #expect(model.active?.summary.name == "Two", "successful import finishes its uncancelled refresh/open")
        #expect(model.error == nil)
    }

    @Test func readyReviewWaitsForAnotherSheetAndQuitWaitsForOperations() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let windows = try await populatedWindows(in: dir)
        let model = windows.primary
        let repository = try #require(model.repository)
        let url = dir.appendingPathComponent("reference.fasta")
        let review = ImportReview(urls: [url], destination: nil, destinationName: "Repository root")
        review.load(try await repository.previewImport(urls: [url])) { _ in "Repository root" }
        model.importReviewPending = review
        model.quickOpenVisible = true
        model.presentImportReview(review)
        #expect(model.importReview == nil)
        #expect(windows.terminationReply() == .terminateCancel)
        model.quickOpenVisible = false
        model.flushPendingOpens()
        #expect(model.importReview === review)
        model.endImportReview(review)
        model.busy = true
        #expect(windows.terminationReply() == .terminateCancel)
        model.busy = false
        #expect(try await repository.records().count == 1)
    }

    /// The quit reply refuses queued imports, folder exports, a running quit backup and unsaved
    /// DNA drafts, including one under review, and each refusal leaves the library usable.
    @Test func quitRefusesQueuedWorkAndUnsavedDNADrafts() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let windows = try await populatedWindows(in: dir)
        let model = windows.primary, library = windows.library
        func refused(_ state: String) {
            #expect(windows.terminationReply() == .terminateCancel, "\(state)")
            #expect(!library.terminating, "\(state)")
        }
        model.pendingImports = [PendingImport(urls: [dir.appendingPathComponent("reference.fasta")], destination: nil)]
        refused("queued import")
        model.pendingImports = []
        let export = LibraryExportSession(folderID: nil, scopeName: "Library", liveCount: 1)
        export.phase = .running
        model.libraryExport = export
        refused("folder export")
        model.libraryExport = nil
        library.quitBackupRunning = true
        refused("quit backup running")
        library.quitBackupRunning = false
        model.beginDNAEditing()
        let draft = try #require(model.dnaDraft)
        #expect(draft.edit { try $0.insert(Array("CC".utf8)) })
        refused("DNA draft with changes")
        draft.isReviewing = true
        refused("DNA draft under review")
        draft.isReviewing = false
        model.endDNAEditing()
        #expect(windows.terminationReply() == .terminateNow)
    }

    /// An Export Selection writer that reports when it starts and then waits to be released, so
    /// assertions run while the write is certainly in flight. `abandon()` (for teardown) ends a
    /// write still held without writing, so a failed test never leaves it waiting.
    struct HeldWriter {
        let write: @Sendable (Data, URL, URL) async throws -> Void
        let release: AsyncStream<Void>.Continuation
        private let started: AsyncStream<Void>

        init() {
            let (started, start) = AsyncStream<Void>.makeStream()
            let (released, release) = AsyncStream<Void>.makeStream()
            self.started = started
            self.release = release
            write = { data, url, protected in
                start.yield()
                var allowed = false
                for await _ in released { allowed = true; break }
                guard allowed else { throw CancellationError() }
                try SafeExport.write(data, to: url, protecting: protected)
            }
        }

        func waitUntilStarted() async throws { try await nextEvent(of: started, "The held Export Selection write") }
        func abandon() { release.finish() }
    }

    /// After Save, Export Selection is unfinished work until its file is published, so quit
    /// and window closing cannot cut it off.
    @Test func quitWaitsForASelectionExportThatIsWriting() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let windows = try await populatedWindows(in: dir)
        let model = windows.primary, library = windows.library
        let record = try #require(model.active)
        let region = try #require(SequenceRegion(start: 45, count: 165, length: record.summary.length, circular: false))
        let options = SelectionExportOptions(record: record, region: region, clipped: Result { try RegionExport.clip(record, region: region) })
        let url = dir.appendingPathComponent("selection.gb")
        #expect(!model.hasUnfinishedLibraryWork)

        let writer = HeldWriter()
        defer { writer.abandon() }
        let export = Task { await model.exportSelection(options, to: url, write: writer.write) }
        try await writer.waitUntilStarted()
        #expect(model.hasUnfinishedLibraryWork && WindowLifecycleIssues([model]).working)
        #expect(windows.terminationReply() == .terminateCancel)
        #expect(!library.terminating && !FileManager.default.fileExists(atPath: url.path))
        writer.release.yield()
        await export.value
        #expect(model.error == nil && model.message.hasPrefix("Exported"))
        #expect(try Data(contentsOf: url) == (try options.clipped.get().genbank()))
        #expect(!model.hasUnfinishedLibraryWork)
        #expect(windows.terminationReply() == .terminateNow)
    }

    /// Closing the source window while its region is prepared cancels Export Selection, so Save
    /// never appears on another window and nothing writes unseen by quit. Once writing, the
    /// window cannot close.
    @Test func exportSelectionEndsWithItsWindowAndKeepsItOpenWhileWriting() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let windows = try await populatedWindows(in: dir)
        let record = try #require(windows.primary.active)
        let region = try #require(SequenceRegion(start: 45, count: 165, length: record.summary.length, circular: false))
        func openWindow() async throws -> (UUID, AppModel) {
            let id = windows.prepareWindow(recordID: record.id)
            let model = try #require(windows.model(for: id))
            await model.start()
            #expect(model.windowIsOpen)
            return (id, model)
        }

        // The window closes before the preparation's own check runs, however quickly it finishes.
        let (closedID, closed) = try await openWindow()
        let preparing = Task { await closed.prepareSelectionExport(record, region: region) }
        windows.didClose(closedID)
        #expect(await preparing.value == nil && !closed.windowIsOpen)

        let (id, model) = try await openWindow()
        let options = try #require(await model.prepareSelectionExport(record, region: region))
        let url = dir.appendingPathComponent("selection.gb")
        let writer = HeldWriter()
        defer { writer.abandon() }
        let export = Task { await model.exportSelection(options, to: url, write: writer.write) }
        try await writer.waitUntilStarted()
        #expect(!windows.shouldClose(id) && model.windowIsOpen)
        #expect(model.message == "Finish or cancel the work in this window before closing it.")
        #expect(windows.terminationReply() == .terminateCancel && !windows.library.terminating)
        writer.release.yield()
        await export.value
        #expect(model.error == nil)
        #expect(try Data(contentsOf: url) == (try options.clipped.get().genbank()))

        // A model whose window has closed never starts a write.
        #expect(windows.shouldClose(id))
        windows.didClose(id)
        let late = dir.appendingPathComponent("late.gb")
        await model.exportSelection(options, to: late, write: { _, _, _ in Issue.record("A closed window's export wrote") })
        #expect(!FileManager.default.fileExists(atPath: late.path) && model.selectionExports == 0)
        #expect(windows.terminationReply() == .terminateNow)
    }

    /// Decision 13 labels the DNA a window captured, even when another window's Undo lands
    /// first: edited bases are "derived from" the accession, never a region of it.
    @Test func exportSelectionKeepsTheCapturedVersionsIdentity() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let windows = RepositoryWindows(library: LibrarySession(databaseURL: dir.appendingPathComponent("library/repository.sqlite")))
        await windows.primary.start()
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Fixtures/GenBank/linear.gbk").standardized
        await windows.primary.importURLs([fixture], destination: nil)
        let repo = try #require(windows.primary.repository), imported = try #require(windows.primary.active)
        #expect(imported.bases == "GTGAAATAA" && imported.metadata?.version == "SEQDECKSYN002.1")
        let edited = try await repo.commitDNAOperation(.edit(EditScript([.replace(start: 5, end: 6, bases: "G")])), recordID: imported.id,
                                                       expectedCurrentVersionID: imported.versionID)
        #expect(edited != nil)
        let model = try #require(windows.model(for: windows.prepareWindow(recordID: imported.id)))
        await model.start()
        let captured = try #require(model.active)
        #expect(captured.id == imported.id && captured.versionID == edited && captured.bases == "GTGAAGTAA")
        let region = try #require(SequenceRegion(start: 3, count: 3, length: captured.summary.length, circular: false))
        func expectDerivedRegion(_ when: Comment) async throws {
            let options = try #require(await model.prepareSelectionExport(captured, region: region), when)
            let text = String(decoding: try options.clipped.get().genbank(), as: UTF8.self)
            #expect(try GenBank.parse(text)[0].bases == "AAG", when)
            #expect(text.contains("            Derived from :: \"SEQDECKSYN002.1\""), when)
            #expect(!text.contains("(SEQDECKSYN002.1)"), when)
        }
        try await expectDerivedRegion("before Undo")
        try await repo.undoContent(recordID: imported.id)
        #expect(try await repo.record(id: imported.id).bases == "GTGAAATAA")
        try await expectDerivedRegion("after Undo")
        #expect(model.error == nil)
    }

    @Test func annotationBulkUndoRedoAndHistoryKeepComparisonAndRefreshProteinRows() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await populatedModel(in: dir)
        let repository = try #require(model.repository), record = try #require(model.active)
        let session = ComparisonSession(reference: record)
        model.comparisons[record.id] = session
        model.comparisonVisible = true
        session.compare(inputs: [ComparisonInput(id: "read", name: "Read", bases: record.bases)])
        try await eventually { !session.running && session.results.count == 1 }
        let analysis = try #require(session.selected?.analysisID)
        let original = try #require(try await repository.versionSummaries(recordID: record.id).first)
        let feature = try AnnotationForms.newFeature(type: "CDS", label: "New CDS", location: "31..630", length: record.summary.length)
        try await repository.commitAnnotations(baseline: repository.annotationSnapshot(recordID: record.id), features: [feature], name: "Bulk Add CDS")
        try await model.annotationsChanged(recordID: record.id, selectedID: feature.id)
        try await eventually { session.selectedTranslation?.cds.first?.label == "New CDS" }
        #expect(model.comparisons[record.id] === session && model.comparisonVisible)
        #expect(session.selected?.analysisID == analysis)
        await model.undoAnnotation()
        try await eventually { session.selectedTranslation?.cds.isEmpty == true }
        #expect(session.selected?.analysisID == analysis)
        await model.undoAnnotation(redo: true)
        try await eventually { session.selectedTranslation?.cds.first?.label == "New CDS" }
        let current = try #require(model.active?.versionID)
        _ = try await model.restoreVersion(recordID: record.id, source: original, expectedCurrentVersionID: current)
        try await eventually { session.selectedTranslation?.cds.isEmpty == true }
        #expect(session.selected?.analysisID == analysis && model.comparisonVisible)
        #expect(try await repository.record(id: record.id).bases == record.bases)
    }

    @Test func cancellingMergeStopsItAndAllowsAFreshMultipleView() async throws {
        let record = try ImageExportRenderTests().record(.linear)
        let session = ComparisonSession(reference: record)
        session.mode = .multiple
        session.compare(inputs: (1...3).map { ComparisonInput(id: "read-\($0)", name: "Read \($0)", bases: record.bases) })
        try await eventually { session.aligningRows }
        session.cancel()
        #expect(!session.running && !session.aligningRows && session.mode == .pairwise)
        let completed = session.results.count
        try await Task.sleep(for: .milliseconds(220))
        #expect(session.alignment == nil && session.results.count == completed)
        session.mode = .multiple
        try await eventually { session.alignment != nil && !session.running }
        #expect(session.alignment?.rows.count == completed + 1)
        session.removeAll()
        #expect(session.queries.isEmpty && session.alignment == nil && !session.running)
    }

    /// SwiftUI asks for the window's minimum size with a zero-width proposal. A caption fixed to
    /// its wrapped height then reported thousands of points, so the whole window content
    /// (sidebar, tabs and lane controls) was laid out taller than the window and pushed off screen.
    @Test func virtualGelWorkspaceHasABoundedMinimumHeight() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await populatedModel(in: dir)
        let record = try #require(model.active)
        model.analyze(record)
        try await eventually { !model.activeRestrictionResults.isEmpty }
        model.gelSession = GelSession(lanes: [GelLaneSpec(enzymes: []), GelLaneSpec(enzymes: ["EcoRI"])])
        #expect(model.virtualGelFigure() != nil)
        let minimum = NSHostingController(rootView: VirtualGelWorkspace(model: model)).sizeThatFits(in: .zero)
        ImageExportRegistry.clear() // the measured view notes its size; no other test may see it
        #expect(minimum.height < 600, "minimum height \(Int(minimum.height))")
    }

    @Test func restoreDropsExchangeSessionsAndLateWork() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await populatedModel(in: dir)
        let repository = try #require(model.repository), record = try #require(model.active)
        let snapshot = try await repository.backup()
        let session = ComparisonSession(reference: record)
        model.comparisons[record.id] = session
        session.compare(inputs: [ComparisonInput(id: "pending", name: "Pending", bases: record.bases)])
        model.gelSession = GelSession(lanes: [GelLaneSpec(enzymes: [])])
        model.gelLadderIDs = ["SM1331"]
        let review = ImportReview(urls: [], destination: nil, destinationName: "Root")
        model.importReviewPending = review; model.importReview = review
        model.pendingImports = [PendingImport(urls: [], destination: nil)]
        model.libraryExport = LibraryExportSession(folderID: nil, scopeName: "Library", liveCount: 1)
        model.imageExportProgress = ImageExportProgress(title: "Old")
        model.imageExportOptions.appearance = .dark
        model.richTextToken = UUID()
        model.backupVerification = BackupVerificationRequest(url: snapshot)
        ImageExportRegistry.note(gel: GelExportCanvas(figure: try #require(try ImageExportRenderTests.gelFigure(samples: 1)), size: CGSize(width: 900, height: 460)))
        // Import work is the user's open request: restore refuses rather than dropping it.
        await model.restoreBackup(from: snapshot)
        #expect(model.error?.contains("Finish or cancel the import") == true)
        #expect(model.importReview === review && model.importReviewPending === review && model.pendingImports.count == 1)
        #expect(model.comparisons[record.id] === session && model.richTextToken != nil)
        model.importReviewPending = nil; model.importReview = nil; model.pendingImports = []; model.error = nil
        await model.restoreBackup(from: snapshot)
        #expect(model.error == nil && !model.busy)
        #expect(model.libraryExport == nil && model.imageExportProgress == nil && model.imageExportTask == nil)
        #expect(model.imageExportOptions == ImageExportOptions() && model.richTextToken == nil && model.backupVerification == nil)
        #expect(model.gelLadderIDs == [GelSession.defaultLadder] && model.gelSession.lanes.isEmpty)
        #expect(model.comparisons.isEmpty && !session.running)
        #expect(ImageExportRegistry.gel == nil && ImageExportRegistry.map == nil)
        #expect(try await repository.record(id: record.id).bases == record.bases)
    }

    @Test func closingExportingTabCancelsBeforeWritingAndReleasesBusy() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let windows = try await populatedWindows(in: dir)
        let model = windows.primary
        let record = try #require(model.active)
        let canvas = GelExportCanvas(figure: try #require(try ImageExportRenderTests.gelFigure(samples: 3)), size: CGSize(width: 900, height: 460))
        let target = ImageExportTarget(view: .gel, name: "Gel", recordName: "Test", recordLength: 900, source: .canvas(canvas))
        let options = ImageExportOptions(), output = dir.appendingPathComponent("cancelled.pdf")
        model.runImageExport(target, options: options, plan: target.plan(options, selectionAvailable: false), to: output)
        let task = try #require(model.imageExportTask)
        #expect(model.busy && !model.canExportImage && windows.terminationReply() == .terminateCancel)
        model.close(record.id)
        await task.value
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(!model.busy && model.imageExportTask == nil && model.imageExportProgress == nil && model.error == nil)
    }

    @Test func imageMenusHaveSingleItemsAndNoExtraSeparator() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        ImageExportMenu.addItems(to: menu, view: .sequence) { _ in }
        #expect(menu.items.map(\.title) == ["Copy", "", "Export Image…", "Copy Image"])
        #expect(ImageExportMenu.comparison().items.map(\.title) == ["Export Image…", "Copy Image"])
    }
}
