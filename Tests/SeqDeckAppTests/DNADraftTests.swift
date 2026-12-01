import AppKit
import Testing
@testable import SeqDeckApp
@testable import SeqDeckCore

/// Edit DNA drafts: the pure buffer, its merged edit script against the ADR 0002 engine,
/// and the model flow in isolated temporary libraries. No windows, alerts or app launch.
struct DNADraftBufferTests {
    func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }
    func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }

    @Test func typingContinuesOneStepAndTheScriptReproducesTheDraft() throws {
        var draft = DNADraftBuffer(bases: bytes("AAAACCCCGGGGTTTT"))
        draft.moveCaret(to: 4)
        for letter in "GAT" { try draft.insert([UInt8(ascii: letter.unicodeScalars.first!)]) }
        #expect(text(draft.bases) == "AAAAGATCCCCGGGGTTTT")
        #expect(draft.steps == [.replace(start: 4, end: 4, bases: "GAT")] && draft.caret == 7)
        try draft.deleteBackward()
        #expect(draft.steps == [.replace(start: 4, end: 4, bases: "GA")])
        try draft.deleteBackward(); try draft.deleteBackward()
        #expect(draft.steps.isEmpty && !draft.hasChanges && text(draft.bases) == "AAAACCCCGGGGTTTT")
        // Typing and deleting are one Undo group each; Undo restores bases, script, marks and caret.
        try draft.insert(bytes("TT"))
        #expect(draft.undoName == "Typing")
        try draft.deleteBackward()
        #expect(draft.undoName == "Delete")
        #expect(try draft.script.apply(to: draft.original, topology: .linear) == draft.bases)
    }

    @Test func deletionsWidenButTypingAfterADeletionIsASeparateStep() throws {
        var draft = DNADraftBuffer(bases: bytes("ACGTACGTAC"))
        draft.moveCaret(to: 6)
        try draft.deleteBackward(); try draft.deleteBackward()
        #expect(draft.steps == [.replace(start: 4, end: 6, bases: "")])
        try draft.deleteForward()
        #expect(draft.steps == [.replace(start: 4, end: 7, bases: "")] && text(draft.bases) == "ACGTTAC")
        #expect(draft.marks.deletions == [4] && draft.marks.inserted.isEmpty)
        // A trimmed feature end is not absorbed by later typing: the deletion stays its own step.
        try draft.insert(bytes("G"))
        #expect(draft.steps == [.replace(start: 4, end: 7, bases: ""), .replace(start: 4, end: 4, bases: "G")])
        #expect(draft.marks.inserted == [4..<5])
        #expect(try draft.script.apply(to: draft.original, topology: .linear) == draft.bases)
    }

    @Test func replacingASelectionAbsorbsTheWholeTypedText() throws {
        var draft = DNADraftBuffer(bases: bytes("AAAAAAAAAA"))
        draft.select(2..<5)
        try draft.insert(bytes("C")); try draft.insert(bytes("G")); try draft.insert(bytes("T"))
        try draft.insert(bytes("T"))
        #expect(draft.steps == [.replace(start: 2, end: 5, bases: "CGTT")] && text(draft.bases) == "AACGTTAAAAA")
        try draft.deleteBackward()
        #expect(draft.steps == [.replace(start: 2, end: 5, bases: "CGT")])
        #expect(draft.undoName == "Delete")
        draft.undo(); draft.undo()
        #expect(draft.steps.isEmpty && text(draft.bases) == "AAAAAAAAAA" && draft.selection == 2..<5)
        draft.redo()
        #expect(draft.steps == [.replace(start: 2, end: 5, bases: "CGTT")] && draft.caret == 6)
    }

    @Test func refusalsChangeNothing() throws {
        var draft = DNADraftBuffer(bases: bytes("ACG"))
        #expect(throws: (any Error).self) { try draft.insert(bytes("U")) }
        #expect(throws: (any Error).self) { try draft.insert(bytes("a")) }
        draft.select(0..<3)
        #expect(throws: (any Error).self) { try draft.deleteBackward() }
        #expect(text(draft.bases) == "ACG" && draft.steps.isEmpty && !draft.canUndo)
        draft.moveCaret(to: 0)
        #expect(try draft.deleteBackward() == false)
        draft.moveCaret(to: 3)
        #expect(try draft.deleteForward() == false)
    }

    @Test func marksFollowLaterEdits() {
        var marks = DNADraftBuffer.Marks(inserted: [2..<4, 10..<12], deletions: [6, 20])
        marks = DNADraftBuffer.marks(marks, replacing: 3..<11, with: 0)
        #expect(marks.inserted == [2..<4] && marks.deletions == [3, 12])
        marks = DNADraftBuffer.marks(marks, replacing: 4..<4, with: 2)
        #expect(marks.inserted == [2..<6] && marks.deletions == [3, 14])
    }

    @Test func summariesUseOneBasedCoordinates() {
        let summary = DNAChangeSummary([.replace(start: 0, end: 0, bases: "GG"), .replace(start: 10, end: 15, bases: ""),
                                        .replace(start: 3, end: 4, bases: "T"), .replace(start: 20, end: 22, bases: "ACGTA")], lengthBefore: 100)
        #expect(summary.lines == ["Insert 2 bp before base 1 (GG)", "Delete 11–15 (5 bp)", "Substitute base 4 with T", "Replace 21–22 (2 bp) with 5 bp (ACGTA)"])
        #expect(summary.lengthAfter == 100 && summary.totals == "+2 bp inserted · −5 bp deleted · 2 bp replaced by 5 bp · 1 bp substituted")
    }

    @Test func pendingEditsMoveDrawnFeaturesLikeTheBoundaryRule() {
        let edits = [(start: 30, end: 30, count: 5)]
        #expect(DNADraftView.follow(19..<30, through: edits) == 19..<30)   // ends at the bond: not extended
        #expect(DNADraftView.follow(30..<40, through: edits) == 35..<45)   // starts at the bond: shifted
        #expect(DNADraftView.follow(20..<40, through: edits) == 20..<45)   // inner: grows
        #expect(DNADraftView.follow(40..<50, through: [(start: 35, end: 55, count: 0)]) == nil)
        #expect(DNADraftView.follow(30..<50, through: [(start: 40, end: 60, count: 0)]) == 30..<40)
    }

    @Test func aRunOfDeletionsRemovesASiteWhoseFlanksAreBothDeleted() throws {
        let original = Array("ACGTACGTACGTACGTACGT".utf8)
        let site = try AnnotationForms.newFeature(type: "misc_feature", label: "Site", location: "10^11", length: 20)
        let content = RecordVersionContent(name: "Site", originalHeader: "", bases: String(decoding: original, as: UTF8.self), topology: .linear,
                                           metadata: nil, features: [site.replacing(ordinal: 0)], notes: nil)
        var draft = DNADraftBuffer(bases: original)
        draft.moveCaret(to: 11)
        try draft.deleteBackward(); try draft.deleteBackward()
        #expect(draft.steps == [.replace(start: 9, end: 11, bases: "")])
        // The same as deleting the selected bases 10–11 at once.
        let plan = try FeatureTransform.plan(record: content, edits: draft.script)
        #expect(plan.outcomes.first?.status == .removed)
        #expect(try FeatureTransform.plan(record: content, edits: try EditScript.replacement(
            of: #require(SequenceRegion(start: 9, count: 2, length: 20, circular: false)), with: "", topology: .linear)).outcomes.first?.status == .removed)
    }

    /// Merged steps must give the engine the same feature spans as the separate keystrokes would.
    @Test(arguments: [Topology.linear, .circular]) func mergedScriptsPlanLikeSeparateKeystrokes(_ topology: Topology) throws {
        struct Generator: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state }
        }
        let n = 120
        var random = Generator(state: topology == .circular ? 7 : 3)
        let original = (0..<n).map { _ in Array("ACGT".utf8)[Int(random.next() % 4)] }
        // Between-base sites are left out: a merged run of deletions removes a site whose flanks
        // it deletes (see above), where single deletions would leave it attached to new flanks.
        let locations = ["11..30", "complement(25..40)", "join(45..52,53..60)", "61..62", "<70..>80", "order(81..85,90..95)",
                         topology == .circular ? "join(111..120,1..10)" : "100..120", "30..31"]
        let features = try locations.enumerated().map { try AnnotationForms.newFeature(type: "misc_feature", label: "F\($0.offset)", location: $0.element, length: n) }
        let content = RecordVersionContent(name: "Draft", originalHeader: "", bases: String(decoding: original, as: UTF8.self), topology: topology,
                                           metadata: nil, features: features.enumerated().map { $0.element.replacing(ordinal: $0.offset) }, notes: nil)
        for round in 0..<120 {
            var draft = DNADraftBuffer(bases: original), separate = [DNAPrimitive]()
            draft.moveCaret(to: Int(random.next() % UInt64(n + 1)))
            for _ in 0..<(8 + round % 12) {
                let caret = draft.caret, length = draft.bases.count
                switch random.next() % 10 {
                case 0: draft.moveCaret(to: Int(random.next() % UInt64(length + 1)))
                case 1...5:
                    let letter = Array("ACGT".utf8)[Int(random.next() % 4)]
                    try draft.insert([letter]); separate.append(.replace(start: caret, end: caret, bases: String(decoding: [letter], as: UTF8.self)))
                case 6...8:
                    if try draft.deleteBackward() { separate.append(.replace(start: caret - 1, end: caret, bases: "")) }
                default:
                    if try draft.deleteForward() { separate.append(.replace(start: caret, end: caret + 1, bases: "")) }
                }
            }
            #expect(try EditScript(separate).apply(to: original, topology: topology) == draft.bases)
            #expect(try draft.script.apply(to: original, topology: topology) == draft.bases)
            #expect(draft.steps.count <= separate.count)
            guard !separate.isEmpty else { continue }
            let merged = try FeatureTransform.plan(record: content, edits: draft.script)
            let unmerged = try FeatureTransform.plan(record: content, edits: EditScript(separate))
            #expect(merged.outcomes.map(\.after) == unmerged.outcomes.map(\.after), "round \(round): \(draft.steps) vs \(separate)")
            #expect(merged.outcomes.map(\.status) == unmerged.outcomes.map(\.status))
            // Undo returns exactly to the baseline; Redo replays the same script.
            let steps = draft.steps, bases = draft.bases
            while draft.canUndo { draft.undo() }
            #expect(draft.bases == original && draft.steps.isEmpty && draft.marks == DNADraftBuffer.Marks())
            while draft.canRedo { draft.redo() }
            #expect(draft.bases == bases && draft.steps == steps)
        }
    }
}

@MainActor struct DNAOperationModelTests {
    struct TimedOut: Error {}
    func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TimedOut()
    }
    func model(_ directory: URL, fasta: String) async throws -> AppModel {
        let model = AppModel(databaseURL: directory.appendingPathComponent("library/repository.sqlite"))
        await model.start()
        let url = directory.appendingPathComponent("reference.fasta")
        try Data(fasta.utf8).write(to: url)
        await model.importURLs([url], destination: nil)
        #expect(model.error == nil && model.active != nil)
        return model
    }
    func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckPhase5-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func editDNACommitsOneVersionAndUndoAppendsAnUndoVersion() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dna = ImageExportRenderTests.randomDNA(600, seed: 5)
        let model = try await model(dir, fasta: ">Plasmid\n\(dna)\n")
        let repository = try #require(model.repository), record = try #require(model.active)
        let feature = try AnnotationForms.newFeature(type: "misc_feature", label: "Insert", location: "101..200", length: 600)
        try await repository.commitAnnotations(baseline: repository.annotationSnapshot(recordID: record.id), features: [feature], name: "Add")
        try await model.annotationsChanged(recordID: record.id, selectedID: feature.id)
        let before = try #require(model.active)

        model.beginDNAEditing()
        let draft = try #require(model.activeDNADraft)
        try await eventually { draft.baselineContent != nil }
        #expect(model.dnaEditingBlocker == nil && model.wholeRecordOperationBlocker != nil)
        draft.moveCaret(to: 150)
        #expect(draft.edit { try $0.insert(Array("GAATTC".utf8)) })
        draft.moveCaret(to: 300)
        #expect(draft.edit { try $0.deleteForward() })
        #expect(draft.changeCount == 2 && draft.lengthAfter == 605)
        // ⌘Z inside the draft steps back through draft groups only.
        #expect(draft.undoTitle(redo: false) == "Undo Delete")
        draft.undo()
        #expect(draft.changeCount == 1 && draft.undoTitle(redo: true) == "Redo Delete")
        draft.redo()
        try await eventually { draft.liveIsCurrent && !draft.planning }
        #expect(draft.live?.grown == 1)

        model.reviewDNADraft()
        try await eventually { model.dnaReview?.plan != nil }
        let review = try #require(model.dnaReview)
        #expect(review.fromDraft && review.canCommit && review.plan?.lengthAfter == 605)
        await model.commitDNAReview(review)
        #expect(model.error == nil && model.dnaDraft == nil && model.dnaReview == nil)
        let after = try #require(model.active)
        #expect(after.summary.length == 605 && after.versionID != before.versionID)
        #expect(try await repository.version(id: after.versionID).kind == .dnaEdit)
        #expect(after.features.first?.rawLocation == "101..206")
        // The selected feature follows the edit by identity.
        #expect(model.selectedFeatureID == feature.id && model.sequenceSelection?.ranges == [100..<206])
        try await eventually { model.restrictionResults[after.id] != nil }
        #expect(model.undoTarget(redo: false) == .annotation && model.undoMenuTitle(redo: false) == "Undo Edit DNA")

        await model.undoAnnotation()
        let undone = try #require(model.active)
        #expect(undone.bases == before.bases && undone.features == before.features)
        #expect(try await repository.version(id: undone.versionID).kind == .undo)
        #expect(model.message.hasPrefix("Undid Edit DNA"))
        try await eventually { model.restrictionResults[undone.id] != nil }
        #expect(model.undoMenuTitle(redo: true) == "Redo Edit DNA")
    }

    @Test func draftReviewFreezesEditsAndUndoUntilDismissed() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await model(dir, fasta: ">Review\nACGTACGT\n")
        model.beginDNAEditing()
        let draft = try #require(model.activeDNADraft)
        #expect(draft.edit { try $0.insert([65]) })
        model.reviewDNADraft()
        #expect(draft.isReviewing && !draft.canUndo)
        let revision = draft.buffer.revision
        #expect(!draft.edit { try $0.insert([67]) })
        draft.undo()
        #expect(draft.buffer.revision == revision)
        try await eventually { model.dnaReview?.plan != nil }
        let review = try #require(model.dnaReview)
        review.cancel()
        model.dnaReview = nil
        model.dnaReviewDismissed()
        await model.commitDNAReview(review)
        #expect(model.active?.bases == "ACGTACGT")
        #expect(draft.canUndo)
        draft.undo()
        #expect(!draft.hasChanges)
    }

    @Test func staleDraftsAreRefusedAndKeptButRenamesContinue() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await model(dir, fasta: ">Linear\n\(ImageExportRenderTests.randomDNA(300, seed: 9))\n")
        let repository = try #require(model.repository), record = try #require(model.active)
        model.beginDNAEditing()
        let draft = try #require(model.activeDNADraft)
        try await eventually { draft.baselineContent != nil }
        draft.moveCaret(to: 10)
        #expect(draft.edit { try $0.insert(Array("A".utf8)) })

        // A rename leaves DNA and features alone: the draft continues from the new version.
        await model.renameRecord(id: record.id, name: "Renamed")
        model.reviewDNADraft()
        try await eventually { model.dnaReview?.plan != nil }
        #expect(model.dnaReview?.versionID == model.active?.versionID && draft.baselineVersionID == model.active?.versionID)
        model.dnaReview?.cancel(); model.dnaReview = nil; model.dnaReviewDismissed()

        // An annotation saved elsewhere makes the draft stale: nothing is saved and the draft stays.
        let feature = try AnnotationForms.newFeature(type: "misc_feature", label: "Late", location: "5..20", length: 300)
        try await repository.commitAnnotations(baseline: repository.annotationSnapshot(recordID: record.id), features: [feature], name: "Add")
        model.reviewDNADraft()
        try await eventually { model.error != nil }
        #expect(model.error?.contains("changed since you started editing") == true)
        #expect(model.dnaReview == nil && model.dnaDraft === draft && draft.hasChanges)
        #expect(try await repository.record(id: record.id).summary.length == 300)
        model.error = nil
        model.endDNAEditing()
        #expect(model.dnaDraft == nil)
    }

    @Test func setOriginAndTopologyMapSelectionAndShareUndoRecency() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await model(dir, fasta: ">Circle\n\(ImageExportRenderTests.randomDNA(400, seed: 2))\n")
        let repository = try #require(model.repository), record = try #require(model.active)
        #expect(model.setOriginBlocker != nil)

        model.promptSetTopology()
        try await eventually { model.topologyChange?.result != nil }
        let topology = try #require(model.topologyChange)
        topology.target = .circular
        try await eventually { topology.result != nil && topology.canCommit }
        await model.commitTopologyChange(topology)
        #expect(model.active?.topology == .circular && model.topologyChange == nil)
        #expect(model.undoMenuTitle(redo: false) == "Undo Set Topology")

        let region = try #require(SequenceRegion(start: 50, count: 20, length: 400, circular: true))
        model.chooseSequence(SequenceSelection(region: region))
        model.promptSetOrigin(at: 100)
        try await eventually { model.dnaReview?.plan != nil }
        let review = try #require(model.dnaReview)
        #expect(review.originText == "101" && review.canCommit)
        review.originText = "0"
        #expect(!review.canCommit && review.error != nil)
        review.originText = "101"
        try await eventually { review.plan != nil && review.canCommit }
        await model.commitDNAReview(review)
        let rotated = try #require(model.active)
        #expect(rotated.bases == String(record.bases.dropFirst(100) + record.bases.prefix(100)))
        #expect(model.sequenceSelection?.region == SequenceRegion(start: 350, count: 20, length: 400, circular: true))
        #expect(model.undoMenuTitle(redo: false) == "Undo Set Origin")

        // A newer library change wins ⌘Z; after it, the DNA operation is next.
        await model.renameRecord(id: record.id, name: "Circle renamed")
        #expect(model.undoMenuTitle(redo: false) == "Undo Rename")
        if case .library(let change)? = model.undoTarget(redo: false) { await model.applyLibraryUndo(change, redo: false) }
        await model.refreshAnnotationUndo()
        #expect(model.undoMenuTitle(redo: false) == "Undo Set Origin")
        await model.undoAnnotation()
        #expect(model.active?.bases == record.bases && model.active?.topology == .circular)
        #expect(try await repository.record(id: record.id).summary.name == "Circle")
    }
}

/// The draft canvas on a 100 kb record: keystrokes splice and repaint the visible rows only.
@MainActor struct DNADraftCanvasTests {
    @Test func typingOnAHundredKilobaseDraftStaysResponsive() throws {
        let length = 100_000
        let bases = ImageExportRenderTests.randomDNA(length, seed: 21)
        let features = try (0..<300).map { index in
            try AnnotationForms.newFeature(type: index % 3 == 0 ? "CDS" : "misc_feature", label: "F\(index)",
                                           location: "\(index * 330 + 1)..\(index * 330 + 600)", length: length).replacing(ordinal: index)
        }
        let summary = RecordSummary(id: UUID().uuidString, folderID: nil, name: "Large", folderPath: "", length: length, sourceName: "large.gb",
                                    importedAt: "", deletedAt: nil, currentVersionID: UUID().uuidString, topology: .linear)
        let record = DNARecord(summary: summary, bases: bases, originalHeader: "", sha256: Repository.digest(Data(bases.utf8)),
                               topology: .linear, metadata: nil, features: features)
        let session = DNADraftSession(record: record, selection: nil)
        let view = DNADraftView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        view.attach(session)
        view.fit(width: 900, force: true)
        let rows = (length + view.columns - 1) / view.columns
        #expect(view.columns == 80 || view.columns == 90 || view.columns == 70)
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: NSRect(x: 0, y: 0, width: 900, height: 700)))
        session.moveCaret(to: 50_000)
        let clock = ContinuousClock(), started = clock.now
        for index in 0..<300 {
            if index % 10 == 9 { session.edit { try $0.deleteBackward() } } else { session.edit { try $0.insert([UInt8(ascii: "A")]) } }
            view.cacheDisplay(in: NSRect(x: 0, y: 0, width: 900, height: 700), to: image)
        }
        let elapsed = clock.now - started
        print("100 kb draft, 300 edits and offscreen repaints: \(elapsed)")
        // Typing and backspacing at one place stay one step.
        #expect(session.changeCount == 1 && session.lengthAfter == length + 240)
        #expect(session.buffer.bases.count == length + 240 && view.frame.height >= CGFloat(rows) * 20)
        #expect(try session.buffer.script.apply(to: Array(bases.utf8), topology: .linear) == session.buffer.bases)
        // Generous: about 10 ms per keystroke including a full repaint of the visible rows.
        #expect(elapsed < .seconds(3), "300 keystrokes took \(elapsed)")
        session.cancelPlanning()
    }
}
