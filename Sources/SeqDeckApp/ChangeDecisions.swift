import Foundation
import SeqDeckCore

// Accept and Reject decisions for the comparison Changes list. Pure and
// session only: nothing here writes DNA; `ChangeDecisions.selection(in:)` feeds `ChangeReview.stage`.

/// A proposal's identity across recomputed reviews of one reference snapshot: its reference interval
/// and new bases. Proposal IDs are positions in one review and change when a read is added or removed.
struct ChangeKey: Hashable, Sendable {
    let range: Range<Int>
    let replacement: String
    init(_ proposal: ChangeProposal) { range = proposal.range; replacement = proposal.replacement }
}

/// Lookup tables for one review, built once when it is computed.
struct ChangeReviewIndex {
    let review: ChangeReview
    /// Per proposal.
    let keys: [ChangeKey]
    let ids: [ChangeKey: Int]
    /// The alternatives' keys per conflict.
    let conflictKeys: [Set<ChangeKey>]

    init(_ review: ChangeReview) {
        let keys = review.proposals.map(ChangeKey.init)
        var ids = [ChangeKey: Int](minimumCapacity: keys.count)
        for (id, key) in keys.enumerated() { ids[key] = id }
        self.review = review; self.keys = keys; self.ids = ids
        conflictKeys = review.conflicts.map { conflict in Set(conflict.alternatives.map { keys[$0] }) }
    }
    var proposals: [ChangeProposal] { review.proposals }
    /// Conflict alternatives' keys when `id` is in a conflict, otherwise empty.
    func context(_ id: Int) -> Set<ChangeKey> { review.proposals[id].conflict.map { conflictKeys[$0] } ?? [] }
}

/// Reference-coordinate scope captured from one displayed version.
struct ChangeScope {
    let recordID: String
    let versionID: String
    let isFeature: Bool
    private let ranges: [Range<Int>]

    init?(record: DNARecord, selection: SequenceSelection?) {
        guard let selection, !selection.ranges.isEmpty else { return nil }
        if case let .feature(id) = selection.source {
            guard let feature = record.features.first(where: { $0.id == id }), !feature.location.hasUnresolvedParts else { return nil }
            isFeature = true
        } else { isFeature = false }
        recordID = record.id
        versionID = record.versionID
        var pieces: [Range<Int>] = []
        for range in selection.ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where !range.isEmpty {
            if let last = pieces.last, range.lowerBound <= last.upperBound {
                pieces[pieces.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else { pieces.append(range) }
        }
        guard !pieces.isEmpty else { return nil }
        ranges = pieces
    }

    func contains(_ change: ChangeProposal) -> Bool {
        // All equivalent placements must fit. Insertions also need the selected
        // base on each side of every possible bond.
        let window = change.window
        return ranges.contains { piece in
            if change.kind == .insertion {
                return piece.lowerBound < window.lowerBound && window.upperBound < piece.upperBound
            }
            return piece.lowerBound <= window.lowerBound && window.upperBound <= piece.upperBound
        }
    }
}

enum ChangeRowState: Equatable {
    /// Eligible, without alternatives, not yet decided.
    case pending
    case accepted
    /// In a conflict where nothing is chosen yet: it needs an explicit choice (ADR 0002, Accept change from a comparison).
    case unresolved
    /// The chosen alternative of its conflict.
    case chosen
    /// Another alternative of its conflict is chosen.
    case notChosen
    /// Cannot be accepted (`ChangeProposal.ineligibility`).
    case ineligible
    /// Hidden from the review for this session; Undo Reject restores it.
    case rejected

    var isAccepted: Bool { self == .accepted || self == .chosen }
}

struct ChangeCounts: Equatable {
    var accepted = 0, pending = 0, unresolvedConflicts = 0, ineligible = 0, rejected = 0
    /// For example "4 accepted · 1 conflict unresolved".
    var summary: String {
        var parts = ["\(accepted.formatted()) accepted"]
        if pending > 0 { parts.append("\(pending.formatted()) to review") }
        if unresolvedConflicts > 0 { parts.append("\(unresolvedConflicts.formatted()) conflict\(unresolvedConflicts == 1 ? "" : "s") unresolved") }
        if ineligible > 0 { parts.append("\(ineligible.formatted()) cannot be accepted") }
        if rejected > 0 { parts.append("\(rejected.formatted()) rejected") }
        return parts.joined(separator: " · ")
    }
}

/// The user's accept and reject decisions. Nothing is accepted until the user says so, and a proposal in a
/// conflict is accepted only as an explicit choice among its alternatives. Decisions are keyed by the change
/// itself, so they survive a recomputed review of the same reference (for example after adding a read): an
/// acceptance stays only while the proposal is still eligible and has exactly the alternatives it had when
/// it was accepted.
struct ChangeDecisions: Equatable {
    /// Accepted proposals, each with its conflict's alternatives when it was accepted (empty when it had none).
    private(set) var accepted: [ChangeKey: Set<ChangeKey>] = [:]
    /// Rejected proposals, most recent last.
    private(set) var rejected: [ChangeKey] = []
    private var rejectedKeys = Set<ChangeKey>()

    func state(_ id: Int, in index: ChangeReviewIndex) -> ChangeRowState {
        let proposal = index.proposals[id], key = index.keys[id]
        if rejectedKeys.contains(key) { return .rejected }
        guard proposal.isEligible else { return .ineligible }
        guard let conflict = proposal.conflict else { return accepted[key] != nil ? .accepted : .pending }
        if accepted[key] != nil { return .chosen }
        return index.review.conflicts[conflict].alternatives.contains { accepted[index.keys[$0]] != nil } ? .notChosen : .unresolved
    }

    /// Accepts an eligible proposal. In a conflict this chooses it, dropping any chosen alternative that
    /// cannot be staged with it. Returns false for an ineligible proposal.
    @discardableResult mutating func accept(_ id: Int, in index: ChangeReviewIndex) -> Bool {
        let proposal = index.proposals[id], key = index.keys[id]
        guard proposal.isEligible else { return false }
        undoReject(key)
        for other in proposal.incompatible { accepted[index.keys[other]] = nil }
        accepted[key] = index.context(id)
        return true
    }

    mutating func unaccept(_ id: Int, in index: ChangeReviewIndex) { accepted[index.keys[id]] = nil }

    /// Accepts a pending or undecided proposal, or withdraws an acceptance.
    mutating func toggle(_ id: Int, in index: ChangeReviewIndex) {
        if state(id, in: index).isAccepted { unaccept(id, in: index) } else { accept(id, in: index) }
    }

    /// Hides a proposal from the staged set for this session.
    mutating func reject(_ id: Int, in index: ChangeReviewIndex) {
        let key = index.keys[id]
        accepted[key] = nil
        if rejectedKeys.insert(key).inserted { rejected.append(key) }
    }

    mutating func undoReject(_ key: ChangeKey) {
        if rejectedKeys.remove(key) != nil { rejected.removeAll { $0 == key } }
    }

    /// Restores the most recently rejected proposal still in the review.
    @discardableResult mutating func undoLastReject(in index: ChangeReviewIndex) -> Int? {
        guard let position = rejected.lastIndex(where: { index.ids[$0] != nil }) else { return nil }
        let key = rejected.remove(at: position)
        rejectedKeys.remove(key)
        return index.ids[key]
    }

    /// "Accept All Uncontested": every eligible proposal without alternatives that is neither accepted nor
    /// rejected (`ChangeReview.unconflictedEligible`). A bulk action the user chooses; never preselected.
    @discardableResult mutating func acceptAllUncontested(in index: ChangeReviewIndex, within scope: ChangeScope? = nil) -> Int {
        var count = 0
        for id in index.review.unconflictedEligible {
            let key = index.keys[id]
            guard accepted[key] == nil, !rejectedKeys.contains(key), scope?.contains(index.proposals[id]) != false else { continue }
            accepted[key] = []; count += 1
        }
        return count
    }

    /// Uncontested pending proposals that "Accept All Uncontested" would accept.
    func uncontestedPending(in index: ChangeReviewIndex) -> Int {
        index.review.unconflictedEligible.reduce(0) { count, id in
            let key = index.keys[id]
            return count + (accepted[key] == nil && !rejectedKeys.contains(key) ? 1 : 0)
        }
    }

    /// The staging selection: uncontested acceptances, and each conflict's explicit choices.
    func selection(in index: ChangeReviewIndex) -> ChangeSelection {
        var selection = ChangeSelection()
        for key in accepted.keys {
            guard let id = index.ids[key], index.proposals[id].isEligible else { continue }
            if let conflict = index.proposals[id].conflict { selection.choices[conflict, default: []].insert(id) }
            else { selection.accepted.insert(id) }
        }
        return selection
    }

    func counts(in index: ChangeReviewIndex) -> ChangeCounts {
        var counts = ChangeCounts()
        for id in index.proposals.indices {
            switch state(id, in: index) {
            case .accepted, .chosen: counts.accepted += 1
            case .pending: counts.pending += 1
            case .ineligible: counts.ineligible += 1
            case .rejected: counts.rejected += 1
            case .unresolved, .notChosen: break
            }
        }
        counts.unresolvedConflicts = index.review.conflicts.filter { conflict in
            conflict.alternatives.contains { state($0, in: index) == .unresolved }
        }.count
        return counts
    }

    /// Keeps decisions that still apply to a recomputed review of the same reference snapshot.
    mutating func reconcile(with index: ChangeReviewIndex) {
        accepted = accepted.filter { key, context in
            guard let id = index.ids[key], index.proposals[id].isEligible else { return false }
            return context == index.context(id)
        }
        // New evidence can make two chosen alternatives incompatible: both then need a fresh choice.
        let ids = accepted.keys.compactMap { index.ids[$0] }, chosen = Set(ids)
        for id in ids where index.proposals[id].incompatible.contains(where: chosen.contains) { accepted[index.keys[id]] = nil }
    }
}

/// One line of the Changes list: a proposal, or the header of a conflict whose alternatives follow it.
struct ChangeRow: Identifiable, Equatable {
    enum Content: Equatable { case change(Int), conflict(Int) }
    /// The proposal ID, or `-1 - conflict` for a conflict header.
    let id: Int
    let content: Content
    let state: ChangeRowState
    /// An alternative listed under its conflict's header.
    let inConflict: Bool

    /// Proposals in position order, each conflict listed together at its first alternative, without rejected
    /// proposals (and without ineligible ones unless `showIneligible`).
    static func rows(_ index: ChangeReviewIndex, decisions: ChangeDecisions, showIneligible: Bool) -> [ChangeRow] {
        var rows = [ChangeRow](), listed = Set<Int>()
        rows.reserveCapacity(index.proposals.count)
        for proposal in index.proposals {
            if let conflict = proposal.conflict {
                guard listed.insert(conflict).inserted else { continue }
                let alternatives = index.review.conflicts[conflict].alternatives.map { ($0, decisions.state($0, in: index)) }.filter { $0.1 != .rejected }
                guard !alternatives.isEmpty else { continue }
                let resolved = alternatives.contains { $0.1 == .chosen }
                rows.append(ChangeRow(id: -1 - conflict, content: .conflict(conflict), state: resolved ? .chosen : .unresolved, inConflict: false))
                rows += alternatives.map { ChangeRow(id: $0.0, content: .change($0.0), state: $0.1, inConflict: true) }
                continue
            }
            let state = decisions.state(proposal.id, in: index)
            guard state != .rejected, showIneligible || state != .ineligible else { continue }
            rows.append(ChangeRow(id: proposal.id, content: .change(proposal.id), state: state, inConflict: false))
        }
        return rows
    }
}

/// What one Apply Accepted Changes commit did, tracked through the automatic rerun.
struct AppliedChanges: Equatable {
    struct Item: Identifiable, Equatable {
        let id: Int
        /// The applied change with its evidence, in the predecessor's one-based coordinates.
        let summary: String
        /// The applied bases in the new version (the bond for a deletion).
        let range: Range<Int>
        /// Reads that supported it.
        let reads: Set<String>
        /// Supporting reads that still differ there after the rerun; nil until the rerun review is ready.
        var remaining: Int?
        var resolved: Bool { remaining == 0 }
    }
    let name: String
    let versionNumber: Int?
    /// DNA checksum of the new version, as the rerun's reference.
    let referenceSHA256: String
    private(set) var items: [Item]

    init(staged: StagedChangeSet, versionNumber: Int?, referenceSHA256: String) {
        name = staged.actionName; self.versionNumber = versionNumber; self.referenceSHA256 = referenceSHA256
        // Changes are in position order and never overlap, so each moves by the length change of those before it.
        var shift = 0
        items = zip(staged.changes, staged.provenance.changes).enumerated().map { index, pair in
            let (change, evidence) = pair, start = change.range.lowerBound + shift, length = change.replacement.utf8.count
            shift += length - change.range.count
            return Item(id: index, summary: change.summary, range: start..<(start + length), reads: Set(evidence.reads.map(\.queryID)), remaining: nil)
        }
    }

    var evaluated: Bool { items.allSatisfy { $0.remaining != nil } }
    var resolvedCount: Int { items.filter(\.resolved).count }

    /// Counts, per accepted change, the supporting reads that still show a change at or beside its bases in
    /// the review of the new version. Zero means every read that showed it now agrees with the reference there.
    mutating func evaluate(against review: ChangeReview) {
        guard review.reference.sha256 == referenceSHA256 else { return }
        for index in items.indices {
            let low = items[index].range.lowerBound - 1, high = items[index].range.upperBound + 1
            var still = Set<String>()
            for proposal in review.proposals {
                let window = proposal.window
                let touches = window.isEmpty ? (low...high).contains(window.lowerBound) : window.lowerBound < high && low < window.upperBound
                guard touches else { continue }
                still.formUnion(proposal.support.map(\.read.id).filter(items[index].reads.contains))
            }
            items[index].remaining = still.count
        }
    }
}
