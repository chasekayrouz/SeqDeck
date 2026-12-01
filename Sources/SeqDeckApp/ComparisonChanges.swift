import AppKit
import SwiftUI
import SeqDeckCore

// The Changes list of a comparison session: every read's discrepancies
// aggregated into proposed reference edits, reviewed word-processor style and applied as ONE
// `accept_changes` version after the same kind of review as Edit DNA. Aggregation, protein effects,
// staging and planning run detached and cancellable; nothing is accepted automatically.

@MainActor final class ComparisonChanges: ObservableObject {
    enum Status: Equatable {
        case idle
        /// No completed comparison to aggregate.
        case noResults
        /// Queries still aligning.
        case waiting(Int)
        case aggregating(Int)
        case cancelled
        case ready
        case failed(String)
    }
    struct Notice: Equatable {
        let message: String
        /// The reference changed since the comparison ran: offer to re-run against it.
        var offersRerun = false
    }

    @Published private(set) var status = Status.idle
    @Published private(set) var index: ChangeReviewIndex?
    /// Protein effects per proposal for the current annotations; nil while they are computed.
    @Published private(set) var effects: [[ProteinConsequence]]?
    @Published private(set) var decisions = ChangeDecisions()
    @Published private(set) var rows: [ChangeRow] = []
    @Published private(set) var counts = ChangeCounts()
    /// The focused proposal; focusing one selects it in the alignment and in the record's views.
    @Published var focus: Int? { didSet { if focus != oldValue, let focus, !quietFocus { reveal(focus) } } }
    @Published var showIneligible = true { didSet { if showIneligible != oldValue { rebuild() } } }
    @Published var rejectedExpanded = false
    /// The latest rejection, offered for a one-click Undo Reject.
    @Published private(set) var lastRejected: ChangeKey?
    @Published var notice: Notice?
    @Published private(set) var preparing = false
    @Published var applyReview: AcceptChangesReview?
    /// The last commit, tracked through the automatic rerun.
    @Published var applied: AppliedChanges?

    weak var session: ComparisonSession?
    /// Commits staged changes and refreshes the record's views (set by AppModel); returns the new version.
    var commit: ((StagedChangeSet, EditOptions, String) async throws -> (record: DNARecord, versionNumber: Int?))?

    private var key: [UUID]?
    private var cancelledKey: [UUID]?
    private var task: Task<Void, Never>?
    private var effectsKey: (review: Int, annotations: Int)?
    private var effectsTask: Task<Void, Never>?
    private var prepareTask: Task<Void, Never>?
    private var applyReviewGeneration: Int?
    private var generation = 0
    private var quietFocus = false

    var review: ChangeReview? { index?.review }
    var rejectedRows: [Int] { index.map { index in decisions.rejected.compactMap { index.ids[$0] } } ?? [] }
    var uncontestedPending: Int { index.map { decisions.uncontestedPending(in: $0) } ?? 0 }
    var readOnlyReason: String? {
        guard let reference = session?.reference else { return nil }
        if ScratchTab.isScratchID(reference.id) { return "Save the scratch tab before applying changes." }
        if reference.summary.deletedAt != nil { return "Restore the reference from Trash before applying changes." }
        return nil
    }
    var canApply: Bool {
        status == .ready && counts.accepted > 0 && !preparing && applyReview == nil && readOnlyReason == nil && session?.changedReference == nil
    }

    // MARK: Aggregation

    /// Brings the review up to date with the session's completed comparisons. Cheap when nothing changed;
    /// runs only while the Changes list is shown, and waits until every query has finished aligning.
    func update() {
        guard let session, session.showsChanges else { return }
        let active = session.queries.filter(\.active).count + (session.loading > 0 ? 1 : 0)
        guard active == 0 else { stop(); status = .waiting(max(1, session.queries.filter(\.active).count)); return }
        let results = session.results
        guard !results.isEmpty else { stop(); clearReview(); status = .noResults; return }
        let key = results.map(\.analysisID)
        if key == self.key {
            // Current, still aggregating, or failed (Retry starts again).
            if status == .ready { updateEffects() }
            return
        }
        if key == cancelledKey { status = .cancelled; return }
        self.key = key; cancelledKey = nil
        task?.cancel(); generation += 1
        let generation = generation
        status = .aggregating(results.count)
        task = Task { [weak self] in
            // Coalesce results that arrive together; a newer set cancels this one.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) { try ChangeReview(comparisons: results) }
            let outcome = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled, self.generation == generation else { return }
            self.task = nil
            switch outcome {
            case .success(let review): self.install(review)
            case .failure(let error):
                guard !(error is CancellationError) else { return }
                self.clearReview(); self.status = .failed(error.localizedDescription)
            }
        }
    }

    /// Stops aggregating (the list's Cancel button); Retry or a change of reads starts again.
    func cancelAggregation() {
        guard case .aggregating = status else { return }
        cancelledKey = key; stop(); status = .cancelled
    }
    func retry() { cancelledKey = nil; key = nil; update() }

    /// Cancels background work, for example when the session is cancelled or its tab closes. Starts nothing:
    /// the next `update()` brings the list up to date.
    func cancelWork() {
        stop(); effectsTask?.cancel(); effectsTask = nil; effectsKey = nil
        prepareTask?.cancel(); prepareTask = nil; preparing = false
        switch status {
        case .aggregating, .waiting: status = .idle
        default: break
        }
    }

    /// The reference became a new version (Apply, or Re-run after the record changed): decisions in the old
    /// coordinates no longer apply. The last commit's summary stays until its rerun is evaluated.
    func referenceReplaced() {
        cancelWork(); clearReview(); decisions = ChangeDecisions(); lastRejected = nil; notice = nil; applyReview = nil
        status = .idle
    }

    private func stop() { task?.cancel(); task = nil; key = nil; generation += 1 }

    private func clearReview() {
        index = nil; effects = nil; effectsKey = nil; rows = []; counts = ChangeCounts()
        quietFocus = true; focus = nil; quietFocus = false
    }

    private func install(_ review: ChangeReview) {
        let previous = focus.flatMap { id in index?.keys.indices.contains(id) == true ? index?.keys[id] : nil }
        let index = ChangeReviewIndex(review)
        self.index = index
        decisions.reconcile(with: index)
        if let last = lastRejected, index.ids[last] == nil { lastRejected = nil }
        status = .ready
        quietFocus = true; focus = previous.flatMap { index.ids[$0] }; quietFocus = false
        rebuild()
        applied?.evaluate(against: review)
        effects = nil; effectsKey = nil
        updateEffects()
    }

    /// Protein effects of every proposal on the current annotations (display only), detached.
    private func updateEffects() {
        guard let session, let index else { return }
        let key = (review: generation, annotations: session.annotationVersion)
        if let effectsKey, effectsKey == key { return }
        effectsKey = key; effectsTask?.cancel()
        let review = index.review, features = session.reference.features
        guard features.contains(where: { $0.type == "CDS" }) else { effects = review.proposals.map { _ in [] }; return }
        effects = nil
        effectsTask = Task { [weak self] in
            let work = Task.detached(priority: .utility) { try review.proteinEffects(features: features) }
            let outcome = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled, let current = self.effectsKey, current == key else { return }
            self.effects = try? outcome.get()
        }
    }

    /// Annotations changed: protein effects are recomputed; the review itself depends only on DNA.
    func annotationsChanged() { updateEffects() }

    private func rebuild() {
        guard let index else { rows = []; counts = ChangeCounts(); return }
        rows = ChangeRow.rows(index, decisions: decisions, showIneligible: showIneligible)
        counts = decisions.counts(in: index)
    }

    // MARK: Decisions

    func state(_ id: Int) -> ChangeRowState {
        guard let index, index.proposals.indices.contains(id) else { return .pending }
        return decisions.state(id, in: index)
    }

    func toggleAccept(_ id: Int) {
        guard let index, index.proposals.indices.contains(id) else { return }
        decisions.toggle(id, in: index); notice = nil; rebuild()
    }
    /// Accepts (or chooses) the proposal, then focuses the next undecided one, as in a word processor.
    func acceptAndAdvance(_ id: Int) {
        guard let index, index.proposals.indices.contains(id) else { return }
        guard decisions.accept(id, in: index) else { NSSound.beep(); return }
        notice = nil; rebuild(); advance(after: id)
    }
    func reject(_ id: Int) {
        guard let index, index.proposals.indices.contains(id) else { return }
        let next = nextRow(after: id, undecided: false)
        decisions.reject(id, in: index); lastRejected = index.keys[id]; notice = nil; rebuild()
        focus = next ?? rows.last(where: { if case .change = $0.content { return true }; return false })?.id
    }
    func undoReject(_ id: Int) {
        guard let index, index.keys.indices.contains(id) else { return }
        decisions.undoReject(index.keys[id]); if lastRejected == index.keys[id] { lastRejected = nil }
        rebuild(); focus = id
    }
    func undoLastReject() {
        guard let index, let id = decisions.undoLastReject(in: index) else { NSSound.beep(); return }
        lastRejected = nil; rebuild(); focus = id
    }
    func restoreAllRejected() {
        guard let index else { return }
        for id in rejectedRows { decisions.undoReject(index.keys[id]) }
        lastRejected = nil; rebuild()
    }
    func acceptAllUncontested(within scope: ChangeScope? = nil) {
        guard let index, status == .ready else { return }
        if let scope {
            guard let session, session.changedReference == nil, session.reference.id == scope.recordID,
                  session.reference.versionID == scope.versionID else { return }
        }
        let count = decisions.acceptAllUncontested(in: index, within: scope)
        notice = count == 0 && scope != nil ? Notice(message: "No pending uncontested changes fit entirely inside this selection.") : nil
        rebuild()
    }
    func clearAccepted() {
        guard let index else { return }
        for id in index.proposals.indices where decisions.state(id, in: index).isAccepted { decisions.unaccept(id, in: index) }
        rebuild()
    }

    /// Moves the focus to the next (or previous) change row.
    func move(_ delta: Int) {
        let ids = rows.compactMap { row -> Int? in if case .change(let id) = row.content { return id }; return nil }
        guard !ids.isEmpty else { return }
        guard let focus, let position = ids.firstIndex(of: focus) else { self.focus = delta > 0 ? ids.first : ids.last; return }
        self.focus = ids[min(ids.count - 1, max(0, position + delta))]
    }
    private func advance(after id: Int) {
        if let next = nextRow(after: id, undecided: true) { focus = next }
    }
    /// The next change row after `id`, optionally only one that still needs a decision (then wrapping).
    private func nextRow(after id: Int, undecided: Bool) -> Int? {
        func candidate(_ row: ChangeRow) -> Bool {
            guard case .change = row.content else { return false }
            return !undecided || row.state == .pending || row.state == .unresolved
        }
        let position = rows.firstIndex { $0.id == id } ?? -1
        if let next = rows[(position + 1)...].first(where: candidate) { return next.id }
        return undecided ? rows.first { candidate($0) && $0.id != id }?.id : nil
    }

    // MARK: Selection

    private func reveal(_ id: Int) {
        guard let session, let index, index.proposals.indices.contains(id) else { return }
        session.reveal(index.proposals[id])
    }
    /// Selects the change's bases in the record's sequence and returns to it.
    func showInSequence(_ id: Int) {
        guard let session, let index, index.proposals.indices.contains(id) else { return }
        if let region = session.referenceRegion(of: index.proposals[id]) { session.selectReference(region, reveal: true) }
    }

    // MARK: Apply

    /// Stages the accepted changes against the record's current version and plans them off the main thread,
    /// then presents the review sheet. Refuses when the record's DNA changed since the comparison ran.
    func prepareApply() {
        guard let session else { return }
        if session.changedReference != nil { notice = Self.staleNotice(session.reference.summary.name); return }
        guard let index, canApply else { return }
        let selection = decisions.selection(in: index)
        guard !selection.accepted.isEmpty || !selection.choices.isEmpty else { notice = Notice(message: "Accept at least one change first."); return }
        guard let repository = session.repository else { notice = Notice(message: "The library is not open; nothing was changed."); return }
        let review = index.review, recordID = session.reference.id, name = session.reference.summary.name
        let unresolved = counts.unresolvedConflicts, generation = generation
        preparing = true; notice = nil
        prepareTask = Task { [weak self] in
            do {
                let record = try await repository.record(id: recordID)
                let version = try await repository.version(id: record.versionID)
                try Task.checkCancellation()
                guard version.content.bases == review.reference.bases, version.content.topology == review.reference.topology else {
                    guard let self else { return }
                    self.preparing = false
                    _ = self.session?.rebind(record)
                    self.notice = Self.staleNotice(name)
                    return
                }
                let content = version.content
                let work = Task.detached(priority: .userInitiated) { () throws -> (StagedChangeSet, EditPlan) in
                    let staged = try review.stage(selection, against: content)
                    try Task.checkCancellation()
                    return (staged, try staged.plan(record: content))
                }
                let (staged, plan) = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                guard let self, !Task.isCancelled else { return }
                self.preparing = false; self.prepareTask = nil
                guard self.generation == generation, self.status == .ready,
                      self.session?.changedReference == nil,
                      let currentIndex = self.index, self.decisions.selection(in: currentIndex) == selection else {
                    self.notice = Notice(message: "The comparison or your decisions changed. Review the current proposals and try again.")
                    return
                }
                self.applyReviewGeneration = generation
                self.applyReview = AcceptChangesReview(staged: staged, plan: plan, content: content, versionID: version.id, versionNumber: version.number,
                                                       recordName: record.summary.name, unresolvedConflicts: unresolved, owner: self)
            } catch {
                guard let self, !(error is CancellationError) else { return }
                self.preparing = false; self.prepareTask = nil
                self.notice = Notice(message: error.localizedDescription)
            }
        }
    }

    static func staleNotice(_ name: String) -> Notice {
        Notice(message: "‘\(name)’ changed since this comparison ran. Re-run the comparison against its current version, then review the changes again; nothing was changed.",
               offersRerun: true)
    }

    /// Commits the reviewed changes as one version, then re-runs the comparison against it.
    func commit(_ review: AcceptChangesReview) async {
        guard applyReview === review, applyReviewGeneration == generation, session?.changedReference == nil, status == .ready else {
            review.failed("The comparison changed. Cancel and review the current proposals.")
            return
        }
        guard let commit else { review.failed("The library is not open; nothing was changed."); return }
        do {
            let outcome = try await commit(review.staged, review.options, review.versionID)
            applied = AppliedChanges(staged: review.staged, versionNumber: outcome.versionNumber,
                                     referenceSHA256: ComparisonInput(record: outcome.record).sha256)
            applyReview = nil
            session?.adopt(outcome.record)
        } catch {
            // A moved record cannot take these changes: close the review and explain.
            if let session, let repository = session.repository, let record = try? await repository.record(id: session.reference.id),
               record.versionID != review.versionID {
                applyReview = nil
                if session.rebind(record), session.changedReference != nil { notice = Self.staleNotice(record.summary.name) }
                else { notice = Notice(message: "‘\(record.summary.name)’ changed while the changes were reviewed. Apply them again to review them against its current version; nothing was changed.") }
                return
            }
            review.failed(error.localizedDescription)
        }
    }

    /// Re-runs the comparison against the record's current version after it changed.
    func rerunAgainstCurrent() {
        applied = nil; notice = nil
        session?.rerunAgainstChangedReference()
    }
}

/// The pre-commit review of staged changes: the `EditPlan` the commit recomputes, with the user's Extend
/// choices and removals of blocked features (ADR 0002 decisions 1 and 7). Every replan is detached.
@MainActor final class AcceptChangesReview: ObservableObject, Identifiable {
    let id = UUID()
    let staged: StagedChangeSet
    let content: RecordVersionContent
    let versionID: String
    let versionNumber: Int
    let recordName: String
    let unresolvedConflicts: Int
    @Published private(set) var plan: EditPlan
    @Published private(set) var planning = false
    @Published private(set) var committing = false
    /// A failed commit, shown in the sheet; Accept can be tried again.
    @Published private(set) var error: String?
    /// A failed replan: the shown plan does not match the choices, so Accept is unavailable.
    @Published private(set) var planError: String?
    @Published private(set) var options = EditOptions()
    private weak var owner: ComparisonChanges?
    private var task: Task<Void, Never>?
    private var generation = 0

    init(staged: StagedChangeSet, plan: EditPlan, content: RecordVersionContent, versionID: String, versionNumber: Int,
         recordName: String, unresolvedConflicts: Int, owner: ComparisonChanges) {
        self.staged = staged; self.plan = plan; self.content = content; self.versionID = versionID; self.versionNumber = versionNumber
        self.recordName = recordName; self.unresolvedConflicts = unresolvedConflicts; self.owner = owner
    }

    /// Features that block the change, whether or not the user removes them.
    var blocking: [FeatureOutcome] { plan.outcomes.filter { $0.status == .blocked || $0.removedByUser } }
    var unremovedBlocked: Int { plan.blocked.count }
    var canCommit: Bool { !planning && !committing && planError == nil && plan.canCommit }
    var readCount: Int { Set(staged.provenance.changes.flatMap { $0.reads.map(\.queryID) }).count }

    func isRemoved(_ id: String) -> Bool { options.removedFeatureIDs.contains(id) }
    func setRemoved(_ id: String, _ removed: Bool) {
        if removed { options.removedFeatureIDs.insert(id) } else { options.removedFeatureIDs.remove(id) }
        replan()
    }
    func isExtended(_ extension: FeatureExtension) -> Bool { options.extensions.contains(`extension`) }
    func setExtended(_ extension: FeatureExtension, _ on: Bool) {
        if on { options.extensions.insert(`extension`) } else { options.extensions.remove(`extension`) }
        replan()
    }

    private func replan() {
        task?.cancel(); generation += 1; planning = true; planError = nil; error = nil
        let generation = generation, staged = staged, content = content, options = options
        task = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) { try staged.plan(record: content, options: options) }
            let outcome = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled, self.generation == generation else { return }
            self.planning = false
            switch outcome {
            case .success(let plan): self.plan = plan
            case .failure(let error): if !(error is CancellationError) { self.planError = error.localizedDescription }
            }
        }
    }

    func commit() {
        guard canCommit, let owner else { return }
        committing = true; error = nil
        Task { await owner.commit(self) }
    }
    func cancelPlanning() { task?.cancel() }
    func cancel() {
        guard !committing else { return }
        cancelPlanning()
        owner?.applyReview = nil
    }
    func failed(_ message: String) { committing = false; error = message }
}

// MARK: - Session seams

extension ComparisonSession {
    /// The reference bases a proposal concerns: an indel's whole equivalence window (the run it can slide
    /// across), otherwise its bases; the flanking bases of an insertion that cannot slide.
    func referenceRegion(of proposal: ChangeProposal) -> SequenceRegion? {
        let n = reference.bases.utf8.count, circular = reference.topology == .circular
        let shown = (proposal.kind == .insertion || proposal.kind == .deletion) && !proposal.window.isEmpty ? proposal.window : proposal.range
        guard n > 0 else { return nil }
        if shown.isEmpty { return ComparisonReferenceSpan.region(bond: shown.lowerBound, length: n, circular: circular) }
        return SequenceRegion(start: shown.lowerBound % n, count: min(n, shown.count), length: n, circular: circular && shown.upperBound > n)
    }

    /// Focuses a proposal: a supporting read's own event in the pairwise view, its window in the multiple
    /// alignment, and its reference bases in the record's views (never while the reference is stale).
    func reveal(_ proposal: ChangeProposal) {
        let supporters = proposal.support + proposal.excludedSupport
        if !supporters.contains(where: { $0.read.id == selectedID }), let first = supporters.first(where: { read in results.contains { $0.id == read.read.id } }) {
            select(first.read.id)
        }
        if let comparison = selected, let support = supporters.first(where: { $0.read.id == comparison.id }),
           let columns = Self.columns(of: support.placedRange, in: comparison) {
            selection = columns; focusColumn = columns.lowerBound
            differenceIndex = comparison.differences.firstIndex { $0.columns.overlaps(columns) } ?? -1
        }
        if let alignment, let columns = Self.alignmentColumns(of: proposal, in: alignment) { msaTarget = columns; msaSelection = columns }
        navigationToken += 1
        if let region = referenceRegion(of: proposal) { selectReference(region, reveal: false) }
    }

    /// Pairwise columns of a read's alignment event at reference `placed` (a bond for an insertion).
    static func columns(of placed: Range<Int>, in comparison: SequenceComparison) -> Range<Int>? {
        let n = comparison.reference.bases.utf8.count, circular = comparison.reference.topology == .circular
        guard n > 0 else { return nil }
        func wrap(_ x: Int) -> Int { circular ? x % n : x }
        let bases = Set(placed.map(wrap)), bonds = Set((placed.lowerBound...placed.upperBound).map(wrap))
        var first: Int?, last: Int?
        for (index, column) in comparison.columns.enumerated() {
            let hit = column.referencePosition.map(bases.contains) ?? (placed.isEmpty ? column.referenceBoundary == wrap(placed.lowerBound) : bonds.contains(column.referenceBoundary))
            if hit { if first == nil { first = index }; last = index }
        }
        guard let first, let last else { return nil }
        return first..<(last + 1)
    }

    /// Multiple-alignment columns spanning a proposal's window, with the insertion groups at its edges for
    /// changes that insert bases.
    static func alignmentColumns(of proposal: ChangeProposal, in alignment: MultipleAlignment) -> Range<Int>? {
        let n = alignment.reference.bases.utf8.count, circular = alignment.reference.topology == .circular
        guard n > 0, !alignment.columns.isEmpty else { return nil }
        let window = proposal.window, inserts = proposal.kind == .insertion || proposal.kind == .replacement
        func bond(_ b: Int) -> Int { circular ? b % n : min(b, n) }
        func group(_ b: Int) -> Range<Int> { alignment.insertionColumns(bond: bond(b)) }
        var low: Int, high: Int
        if window.isEmpty {
            let insertion = group(window.lowerBound)
            if !insertion.isEmpty { return insertion }
            low = window.lowerBound > 0 ? alignment.referenceColumns[window.lowerBound - 1] : alignment.referenceColumns[0]
            high = window.lowerBound < n ? alignment.referenceColumns[window.lowerBound % n] + 1 : alignment.referenceColumns[n - 1] + 1
        } else {
            let end = min(window.upperBound, n)
            low = alignment.referenceColumns[window.lowerBound % n]; high = alignment.referenceColumns[end - 1] + 1
            if inserts {
                let before = group(window.lowerBound), after = group(window.upperBound)
                if !before.isEmpty { low = min(low, before.lowerBound) }
                if !after.isEmpty, after.lowerBound >= high { high = after.upperBound }
            }
        }
        guard low < high else { return nil }
        return low..<high
    }
}

// MARK: - Committing

extension AppModel {
    /// Commits staged comparison changes as ONE `accept_changes` version (one undo step) and shows the new
    /// DNA in the record's views. The caller re-runs the comparison against the returned record.
    func commitAcceptedChanges(_ staged: StagedChangeSet, recordID: String, expectedCurrentVersionID: String,
                               options: EditOptions) async throws -> (record: DNARecord, versionNumber: Int?) {
        guard let repository else { throw SeqDeckError.message("The library is not open; nothing was changed.") }
        guard canMutate else { throw SeqDeckError.message("SeqDeck is finishing another library task. Try again when it is done; nothing was changed.") }
        guard !isScratchTab(recordID), dnaDraft?.recordID != recordID else {
            throw SeqDeckError.message("Save the scratch tab or finish the DNA draft before applying changes.")
        }
        busy = true
        defer { busy = false }
        let versionID = try await repository.commitAcceptedChanges(staged, recordID: recordID, expectedCurrentVersionID: expectedCurrentVersionID, options: options)
        // The shared hook stamps ⌘Z recency and refreshes DNA-derived state; the caller re-runs the comparison.
        guard let record = await noteContentOperation(recordID: recordID, name: staged.actionName, keepingComparison: true) else {
            throw SeqDeckError.message("The changes were accepted, but the record could not be reloaded. Close and reopen its tab.")
        }
        let number = try? await repository.version(id: versionID).number
        message = (staged.changes.count == 1 ? "Accepted 1 change" : "Accepted \(staged.changes.count.formatted()) changes") + " · Undo available"
        return (record, number)
    }
}
