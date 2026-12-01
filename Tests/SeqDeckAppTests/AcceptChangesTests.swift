import AppKit
import Testing
@testable import SeqDeckApp
@testable import SeqDeckCore

/// Tests accepting, rejecting and applying proposals from the Changes list in isolated temporary
/// libraries. No windows, app launch or daily preferences.
@MainActor struct AcceptChangesTests {
    struct TimedOut: Error {}

    /// 132 bp with AAAA at 32..35 and GGGG at 68..71 (one-based), as in the core accept-change tests.
    static let reference = "CTGAAGGTTATCGTACTAACCGGCATGTAACAAAAGCGGTACGCGGCTGTCTCGAACCAACAGTGGCGGGGACTGTGCTTGATAACGTCATGGCGGATTACCGTGGCTCTCGTAGCTATGGAAGCAATTCCT"

    /// The reference lacking one A of AAAA, with one more G in GGGG and `base` at zero-based 103 (a T).
    static func read(_ base: Character) -> String {
        var bases = Array(reference)
        bases[103] = base; bases.insert("G", at: 69); bases.remove(at: 33)
        return String(bases)
    }
    static func reads(_ extra: [Character] = []) -> [ComparisonInput] {
        ([read("C"), read("A"), ComparisonEngine.reverseComplement(read("C"))] + extra.map(read)).enumerated().map {
            ComparisonInput(id: "read-\($0.offset + 1)", name: "Read \($0.offset + 1)", bases: $0.element)
        }
    }
    static func review(_ reads: [ComparisonInput]) throws -> ChangeReview {
        let ref = ComparisonInput(id: "reference", name: "Reference", bases: reference, topology: .linear)
        return try ChangeReview(comparisons: reads.map { try ComparisonEngine.compare(reference: ref, query: $0, intent: .whole) })
    }

    func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<1_500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TimedOut()
    }

    // MARK: Decisions

    @Test func decisionsAreExplicitAndConflictsNeedAChoice() throws {
        let index = ChangeReviewIndex(try Self.review(Self.reads()))
        #expect(index.proposals.map(\.summary) == ["Deletion of 1 bp at 32 · 3 of 3 reads", "Insertion of G after 67 · 3 of 3 reads",
                                                   "T→A at 104 · 1 of 3 reads, 2 differ", "T→C at 104 · 2 of 3 reads, 1 differs"])
        var decisions = ChangeDecisions()
        // Nothing is preselected; the conflict is listed together under its header.
        #expect(index.proposals.indices.map { decisions.state($0, in: index) } == [.pending, .pending, .unresolved, .unresolved])
        #expect(decisions.counts(in: index).summary == "0 accepted · 2 to review · 1 conflict unresolved")
        #expect(ChangeRow.rows(index, decisions: decisions, showIneligible: true).map(\.id) == [0, 1, -1, 2, 3])
        #expect(decisions.selection(in: index) == ChangeSelection())

        // Accept All Uncontested never touches the conflict.
        #expect(decisions.uncontestedPending(in: index) == 2 && decisions.acceptAllUncontested(in: index) == 2)
        #expect(decisions.selection(in: index) == ChangeSelection(accepted: [0, 1]))
        #expect(decisions.counts(in: index).summary == "2 accepted · 1 conflict unresolved")

        // Accepting an alternative chooses it; choosing another replaces it.
        decisions.accept(3, in: index)
        #expect(decisions.state(3, in: index) == .chosen && decisions.state(2, in: index) == .notChosen)
        #expect(decisions.selection(in: index) == ChangeSelection(accepted: [0, 1], choices: [0: [3]]))
        #expect(decisions.counts(in: index).summary == "3 accepted")
        #expect(ChangeRow.rows(index, decisions: decisions, showIneligible: true)[2].state == .chosen)
        decisions.accept(2, in: index)
        #expect(decisions.state(2, in: index) == .chosen && decisions.state(3, in: index) == .notChosen)
        _ = try index.review.stage(decisions.selection(in: index))

        // Reject hides the row and withdraws its acceptance; Undo Reject restores it undecided.
        decisions.reject(2, in: index)
        #expect(decisions.state(2, in: index) == .rejected && decisions.state(3, in: index) == .unresolved)
        #expect(ChangeRow.rows(index, decisions: decisions, showIneligible: true).map(\.id) == [0, 1, -1, 3])
        #expect(decisions.counts(in: index).summary == "2 accepted · 1 conflict unresolved · 1 rejected")
        #expect(decisions.acceptAllUncontested(in: index) == 0)
        decisions.reject(0, in: index)
        #expect(decisions.acceptAllUncontested(in: index) == 0 && decisions.selection(in: index) == ChangeSelection(accepted: [1]))
        #expect(decisions.undoLastReject(in: index) == 0 && decisions.undoLastReject(in: index) == 2 && decisions.undoLastReject(in: index) == nil)
        #expect(decisions.state(2, in: index) == .unresolved && decisions.state(0, in: index) == .pending)
        decisions.toggle(1, in: index)
        #expect(decisions.state(1, in: index) == .pending && decisions.selection(in: index) == ChangeSelection())
    }

    @Test func decisionsSurviveARecomputedReviewOnlyWhereTheyStillApply() throws {
        let index = ChangeReviewIndex(try Self.review(Self.reads()))
        var decisions = ChangeDecisions()
        decisions.acceptAllUncontested(in: index)
        decisions.accept(3, in: index)
        decisions.reject(2, in: index)
        // The same reads again: every decision applies unchanged.
        let same = ChangeReviewIndex(try Self.review(Self.reads()))
        var kept = decisions
        kept.reconcile(with: same)
        #expect(kept == decisions && kept.selection(in: same) == ChangeSelection(accepted: [0, 1], choices: [0: [3]]))
        // A fourth read with T→G at 104 adds an alternative: the earlier choice no longer applies, but the
        // uncontested acceptances and the rejection do.
        let wider = ChangeReviewIndex(try Self.review(Self.reads(["G"])))
        #expect(wider.review.conflicts.map(\.alternatives.count) == [3])
        decisions.reconcile(with: wider)
        #expect(decisions.selection(in: wider) == ChangeSelection(accepted: [0, 1]))
        #expect(decisions.counts(in: wider).unresolvedConflicts == 1 && decisions.counts(in: wider).rejected == 1)
    }

    @Test func appliedChangesFollowTheirBasesIntoTheRerun() throws {
        let review = try Self.review(Self.reads())
        var selection = ChangeSelection(accepted: Set(review.unconflictedEligible))
        selection.choose(3, in: 0)
        let staged = try review.stage(selection)
        let rerun = try review.rerun(against: try staged.updatedReference(review.reference))
        var applied = AppliedChanges(staged: staged, versionNumber: 3, referenceSHA256: rerun.reference.sha256)
        #expect(applied.name == "Accept 3 Changes" && applied.items.map(\.range) == [31..<31, 66..<67, 103..<104])
        // A review of other DNA is not evaluated.
        applied.evaluate(against: review)
        #expect(!applied.evaluated)
        applied.evaluate(against: rerun)
        // The read that showed T→A still does, but none that showed T→C: all three are resolved.
        #expect(rerun.proposals.map(\.summary) == ["C→A at 104 · 1 of 3 reads, 2 oppose"])
        #expect(applied.evaluated && applied.resolvedCount == 3)
        // Reads that still show a change beside an accepted one are counted.
        var unresolved = AppliedChanges(staged: staged, versionNumber: nil, referenceSHA256: review.reference.sha256)
        unresolved.evaluate(against: review)
        #expect(unresolved.items[0].remaining == 3 && unresolved.resolvedCount == 0)
    }

    // MARK: The apply flow

    @Test func acceptingChangesCommitsOneVersionRerunsAndRefusesStaleApply() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckAccept-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = AppModel(databaseURL: dir.appendingPathComponent("library/repository.sqlite"))
        await model.start()
        let url = dir.appendingPathComponent("reference.fasta")
        try Data(">Reference\n\(Self.reference)\n".utf8).write(to: url)
        await model.importURLs([url], destination: nil)
        let repository = try #require(model.repository), imported = try #require(model.active)
        // A CDS over base 104 gives the conflict's alternatives protein effects.
        let cds = try AnnotationForms.newFeature(type: "CDS", label: "Peptide", location: "91..111", length: imported.summary.length)
        try await repository.commitAnnotations(baseline: repository.annotationSnapshot(recordID: imported.id), features: [cds], name: "Add CDS")
        try await model.annotationsChanged(recordID: imported.id, selectedID: nil)
        let record = try #require(model.active)
        #expect(record.features.count == 1)

        model.showComparison()
        let session = try #require(model.comparisons[record.id])
        session.intent = .whole
        session.add(inputs: Self.reads())
        session.showsChanges = true
        let changes = session.changes
        try await eventually { changes.status == .ready && changes.effects != nil }
        #expect(changes.rows.map(\.id) == [0, 1, -1, 2, 3] && changes.counts.accepted == 0)
        #expect(changes.effects?[0].isEmpty == true && changes.effects?[3].map(\.kind) == [.missense])

        // A scoped action stages only uncontested proposals wholly inside the selection.
        model.chooseFeature(cds.id)
        let featureScope = try #require(ChangeScope(record: record, selection: model.sequenceSelection))
        changes.acceptAllUncontested(within: featureScope)
        #expect(featureScope.isFeature && changes.counts.accepted == 0)
        let index = try #require(changes.index)
        let insertion = try #require(index.proposals.first { $0.kind == .insertion })
        model.selectedBases = insertion.window
        let edge = try #require(ChangeScope(record: record, selection: model.sequenceSelection))
        changes.acceptAllUncontested(within: edge)
        #expect(changes.counts.accepted == 0)
        model.selectedBases = (insertion.window.lowerBound - 1)..<(insertion.window.upperBound + 1)
        let inside = try #require(ChangeScope(record: record, selection: model.sequenceSelection))
        changes.acceptAllUncontested(within: inside)
        #expect(changes.counts.accepted == 1 && changes.decisions.state(insertion.id, in: index) == .accepted)
        #expect(try await repository.record(id: record.id).versionID == record.versionID)
        changes.clearAccepted()

        // Focusing a change selects it in the alignment and in the record's sequence.
        changes.focus = 3
        #expect(model.sequenceSelection?.ranges == [103..<104])
        #expect(session.selection.map { session.selected?.columns[$0].compactMap(\.referencePosition) } == [103])

        changes.acceptAllUncontested()
        changes.acceptAndAdvance(3)
        #expect(changes.counts.summary == "3 accepted" && changes.canApply)
        changes.prepareApply()
        try await eventually { changes.applyReview != nil }
        let review = try #require(changes.applyReview)
        #expect(review.canCommit && review.plan.lengthAfter == 132 && review.staged.changes.count == 3)
        #expect(review.plan.outcomes.first?.category == .basesChanged && review.versionID == record.versionID)
        review.commit()
        try await eventually { changes.applyReview == nil && changes.applied?.evaluated == true && changes.status == .ready }

        // ONE accept_changes version, undoable by recency as "Accept 3 Changes".
        let accepted = try await repository.record(id: record.id)
        #expect(try await repository.version(id: accepted.versionID).kind == .acceptChanges)
        #expect(accepted.bases == Self.read("C") && model.active?.bases == accepted.bases)
        #expect(model.undoMenuTitle(redo: false) == "Undo Accept 3 Changes" && model.message.hasPrefix("Accepted 3 changes"))
        // The automatic rerun: the accepted changes are resolved; only the alternative not chosen remains.
        #expect(session.reference.versionID == accepted.versionID && session.changedReference == nil)
        #expect(changes.applied?.resolvedCount == 3 && changes.counts.accepted == 0)
        #expect(changes.index?.proposals.map(\.summary) == ["C→A at 104 · 1 of 3 reads, 2 oppose"])

        // Undo restores the DNA; the comparison is kept as stale, and Apply is refused with Re-run offered.
        await model.undoAnnotation()
        #expect(try await repository.record(id: record.id).bases == Self.reference && model.active?.bases == Self.reference)
        #expect(session.changedReference?.versionID == model.active?.versionID && model.comparisonVisible)
        #expect(model.sequenceSelection == nil)
        changes.acceptAllUncontested(within: inside)
        #expect(changes.counts.accepted == 0)
        changes.acceptAndAdvance(0)
        #expect(!changes.canApply)
        changes.prepareApply()
        #expect(changes.notice?.offersRerun == true && changes.applyReview == nil && !changes.preparing)
        changes.rerunAgainstCurrent()
        try await eventually { changes.status == .ready && !session.running }
        #expect(session.changedReference == nil && session.reference.bases == Self.reference)
        #expect(changes.index?.proposals.count == 4 && changes.counts.accepted == 0 && changes.applied == nil)
        #expect(try await repository.integrityCheck() == "ok")
    }
}
